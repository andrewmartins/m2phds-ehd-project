-- =====================================================================
-- Glucocorticoids in ALL maintenance and treatment-related infection
-- Cohort extraction for a clone-censor-weight (CCW) target trial emulation
-- (protocol v1.0, sections 4.1 and 4.7)
--
-- One row per eligible patient. Python clones each row into the 3 arms:
--     base       : base chemo, no glucocorticoid           -> censor at censor_base_date
--     base_dexa  : base chemo + dexamethasone          -> censor at censor_dexa_date
--     base_pred  : base chemo + prednisone             -> censor at censor_pred_date
-- A null censor date = the clone is never censored for deviating from its arm.
--
-- Time zero (t0) = start of maintenance, set by params.base_definition:
--   'mtx'  : first MTX dispensing after diagnosis (6-MP is rarely simulated
--            in snds_light: 269 patients in the whole database)
--   'both' : first dispensing of the second of MTX / 6-MP (protocol definition) Follow-up starts at t0 in all arms.
--
-- Censoring rules (protocol 4.7):
--   base arm      : first dispensing of any glucocorticoid on/after t0
--   dexa arm      : first prednisone dispensing on/after t0, or t0 + grace
--                   if no dexamethasone was dispensed by then
--   pred arm      : first dexamethasone dispensing on/after t0, or t0 + grace
--                   if no prednisone was dispensed by then
--
-- Drugs are identified by ATC class only: in snds_light the pack, form and
-- brand are drawn at random within the class (see data dictionary).
-- =====================================================================
with params as (
    select
        'mtx'::text        as base_definition,  -- 'mtx' = MTX with or without 6-MP (main); 'both' = MTX and 6-MP (protocol, sensitivity)
        --18                 as max_age_at_diag,  -- age 0-18 at diagnosis (protocol 4.5)
        interval '84 days' as grace,          -- grace period (vary in sensitivity analyses)
        interval '14 days' as outcome_lag,      -- infections counted from t0 + lag (set to 0 for none)
        interval '30 days' as relapse_min_gap,  -- relapse counted from diagnosis + 30 days
        date '2026-11-01'  as end_of_data       -- same as END_OF_DATA in Python (protocol says 2025)
),
-- ---------------------------------------------------------------------
-- Hospital stays: one row per stay (join on eta_num + rsa_num)
-- ---------------------------------------------------------------------
stays as (
    select
        c.eta_num,
        c.rsa_num,
        c.nir_ano_17  as patient_id,
        c.exe_soi_dtd as stay_date,
        b.dgn_pal,
        b.dgn_rel
    from t_mco_c c
    left join t_mco_b b
        on b.eta_num = c.eta_num
       and b.rsa_num = c.rsa_num
),
-- every diagnosis code of a stay (principal, related, associated), one row each
stay_codes as (
    select eta_num, rsa_num, dgn_pal as code from stays where dgn_pal is not null
    union
    select eta_num, rsa_num, dgn_rel        from stays where dgn_rel is not null
    union
    select eta_num, rsa_num, ass_dgn        from t_mco_d where ass_dgn is not null
),
-- ---------------------------------------------------------------------
-- Source population: patients ALL diagnosis (no diagnosis-period limit)
-- Diagnosis date = first stay with C910 in any diagnosis position
-- (birth month is random filler in snds_light, so age uses years only)
-- ---------------------------------------------------------------------
diagnosis as (
    select s.patient_id, min(s.stay_date) as diag_date
    from stays s
    inner join stay_codes sc
        on sc.eta_num = s.eta_num
       and sc.rsa_num = s.rsa_num
    where sc.code = 'C910'
    group by s.patient_id
),
patients as (
    select
        b.ben_nir_psa                                             as patient_id,
        b.ben_sex_cod                                             as sex,
        b.ben_nai_ann::int                                        as birth_year,
        d.diag_date,
        extract(year from d.diag_date)::int                       as diag_year,
        extract(year from d.diag_date)::int - b.ben_nai_ann::int  as age_at_diag,
        b.ben_dcd_dte                                             as death_date,
        v.last_visit_date
    from ir_ben_r b
    inner join diagnosis d
        on d.patient_id = b.ben_nir_psa
    inner join (
        select patient_id, max(stay_date) as last_visit_date
        from stays
        group by patient_id
    ) v
        on v.patient_id = b.ben_nir_psa
    cross join params p
--	where extract(year from d.diag_date)::int - b.ben_nai_ann::int between 0 and p.max_age_at_diag
),
-- ---------------------------------------------------------------------
-- Events
-- ---------------------------------------------------------------------
-- stays with an infectious diagnosis (ICD-10 chapters A/B), not a C910 stay
infection_stays as (
    select distinct s.patient_id, s.stay_date
    from stays s
    inner join stay_codes sc
        on sc.eta_num = s.eta_num
       and sc.rsa_num = s.rsa_num
    where (sc.code like 'A%' or sc.code like 'B%')
      and s.dgn_pal is distinct from 'C910'
),
-- first relapse: C910 principal diagnosis from diagnosis + 30 days, excluding
-- stays coded as history/follow-up (Z85, Z08) anywhere in the stay
relapses as (
    select s.patient_id, min(s.stay_date) as relapse_date
    from stays s
    inner join patients p
        on p.patient_id = s.patient_id
    cross join params pr
    where s.dgn_pal = 'C910'
      and s.stay_date >= p.diag_date + pr.relapse_min_gap
      and not exists (
          select 1
          from stay_codes sc
          where sc.eta_num = s.eta_num
            and sc.rsa_num = s.rsa_num
            and (sc.code like 'Z85%' or sc.code like 'Z08%')
      )
    group by s.patient_id
),
-- first haematopoietic stem cell transplant
transplants as (
    select s.patient_id, min(s.stay_date) as transplant_date
    from stays s
    inner join t_mco_a a
        on a.eta_num = s.eta_num
       and a.rsa_num = s.rsa_num
    where a.cdc_act = 'FELF009'
    group by s.patient_id
),
-- ---------------------------------------------------------------------
-- Outpatient dispensings (ATC class level), from diagnosis to end of data
-- ---------------------------------------------------------------------
rx as (
    select
        p.patient_id,
        epf.exe_soi_dtd as presc_date,
        case
            when ipr.pha_atc_cla in ('L01BA01', 'L04AX03') then 'MTX'
            when ipr.pha_atc_cla =  'L01BB02'              then 'MP'
            when ipr.pha_atc_cla =  'H02AB02'              then 'DEXA'
            when ipr.pha_atc_cla in ('H02AB07', 'H02AB06') then 'PRED'  -- prednisone + prednisolone
        end as drug
    from patients p
    cross join params pr
    inner join er_prs_f epf
        on epf.ben_nir_psa = p.patient_id
    inner join er_pha_f ephf
        on ephf.cle_tec_jnt = epf.cle_tec_jnt
    inner join ir_pha_r ipr
        on ipr.pha_prs_ide = ephf.pha_prs_ide
    where ipr.pha_atc_cla in ('L01BA01', 'L04AX03', 'L01BB02',
                              'H02AB02', 'H02AB07', 'H02AB06')
      and epf.exe_soi_dtd >= p.diag_date
      and epf.exe_soi_dtd <= pr.end_of_data
),
-- ---------------------------------------------------------------------
-- Time zero: start of maintenance (both MTX and 6-MP dispensed)
-- ---------------------------------------------------------------------
-- 'mtx' : t0 = first MTX dispensing
-- 'both': t0 = first dispensing of the second of MTX / 6-MP
maintenance as (
    select
        per_drug.patient_id,
        case when p.base_definition = 'both'
             then max(per_drug.first_date)
             else min(per_drug.first_date) filter (where per_drug.drug = 'MTX')
        end as t0
    from (
        select patient_id, drug, min(presc_date) as first_date
        from rx
        where drug in ('MTX', 'MP')
        group by patient_id, drug
    ) per_drug
    cross join params p
    group by per_drug.patient_id, p.base_definition
    having (p.base_definition = 'both' and count(*) = 2)
        or (p.base_definition = 'mtx'  and bool_or(per_drug.drug = 'MTX'))
),
-- first dispensing of each glucocorticoid on/after t0, and last MTX/6-MP
-- dispensing (proxy for end of maintenance)
rx_after_t0 as (
    select
        m.patient_id,
        min(r.presc_date) filter (where r.drug = 'DEXA')        as first_dexa_date,
        min(r.presc_date) filter (where r.drug = 'PRED')        as first_pred_date,
        max(r.presc_date) filter (where r.drug in ('MTX','MP')) as last_mtx_mp_date
    from maintenance m
    inner join rx r
        on r.patient_id = m.patient_id
       and r.presc_date >= m.t0
    group by m.patient_id
),
-- ---------------------------------------------------------------------
-- Eligible patients: in the cohort at t0, no competing event before t0
-- ---------------------------------------------------------------------
eligible as (
    select
        p.*,
        m.t0,
        (m.t0 + pr.grace)::date as grace_end,
        a.first_dexa_date,
        a.first_pred_date,
        a.last_mtx_mp_date,
        r.relapse_date,
        t.transplant_date
    from patients p
    cross join params pr
    inner join maintenance m  on m.patient_id = p.patient_id
    inner join rx_after_t0 a  on a.patient_id = p.patient_id
    left join relapses r      on r.patient_id = p.patient_id
    left join transplants t   on t.patient_id = p.patient_id
    where (r.relapse_date    is null or r.relapse_date    > m.t0)
      and (t.transplant_date is null or t.transplant_date > m.t0)
      and (p.death_date      is null or p.death_date      > m.t0)
      and m.t0 < pr.end_of_data
),
-- outcome: first infection from t0 + lag
infection_after as (
    select e.patient_id, min(i.stay_date) as infection_date
    from eligible e
    cross join params pr
    inner join infection_stays i
        on i.patient_id = e.patient_id
    where i.stay_date >= e.t0 + pr.outcome_lag
    group by e.patient_id
),
-- covariate: infection-related hospitalisations between diagnosis and t0
prior_infection as (
    select e.patient_id, count(*) as prior_infection_n
    from eligible e
    inner join infection_stays i
        on i.patient_id = e.patient_id
    where i.stay_date >= e.diag_date
      and i.stay_date <  e.t0
    group by e.patient_id
)
select
    e.patient_id,
    e.sex,
    e.birth_year,
    e.age_at_diag,
    e.diag_date,
    e.diag_year,
    coalesce(pi.prior_infection_n, 0) as prior_infection_n,
    case when pi.prior_infection_n > 0 then 1 else 0 end as prior_infection,
    -- time zero and treatment history after t0
    e.t0,
    e.grace_end,
    e.first_dexa_date,
    e.first_pred_date,
    e.last_mtx_mp_date,
    -- observed strategy within the grace period (descriptive only; CCW uses the censor dates)
    case
        when e.first_dexa_date <= e.grace_end and e.first_pred_date <= e.grace_end
             and e.first_dexa_date = e.first_pred_date              then 'mixed'
        when e.first_dexa_date <= e.grace_end
             and (e.first_pred_date is null or e.first_dexa_date < e.first_pred_date) then 'base_dexa'
        when e.first_pred_date <= e.grace_end                       then 'base_pred'
        else 'base'
    end as observed_group,
    -- artificial censoring date per arm (null = not censored for deviation)
    least(e.first_dexa_date, e.first_pred_date)        as censor_base_date,
    least(
        e.first_pred_date,
        case when e.first_dexa_date is null or e.first_dexa_date > e.grace_end
             then e.grace_end end
    )                                                  as censor_dexa_date,
    least(
        e.first_dexa_date,
        case when e.first_pred_date is null or e.first_pred_date > e.grace_end
             then e.grace_end end
    )                                                  as censor_pred_date,
    -- outcome and competing events
    ia.infection_date,
    e.relapse_date,
    e.transplant_date,
    e.death_date,
    e.last_visit_date
from eligible e
left join infection_after ia on ia.patient_id = e.patient_id
left join prior_infection pi on pi.patient_id = e.patient_id
order by e.t0, e.patient_id;