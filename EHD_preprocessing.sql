-- EXPOSURE DATA for injected dexamethasone/prednisolone (exposure status, start/end date of prescription)

with steroid_prescriptions as (
    select
        ibr.ben_nir_psa as participant_id,
        ipr.pha_atc_lib as presc_name,
        epf.exe_soi_dtd as presc_date,
        row_number() over (
        	partition by ibr.ben_nir_psa
        	order by epf.exe_soi_dtd asc, ipr.pha_atc_lib asc
        	) as rn
    from er_prs_f epf
    inner join ir_ben_r ibr
        on ibr.ben_nir_psa = epf.ben_nir_psa
    inner join er_pha_f ephf
        on epf.cle_tec_jnt = ephf.cle_tec_jnt
    inner join ir_pha_r ipr
        on ephf.pha_prs_ide = ipr.pha_prs_ide
    inner join t_mco_c tmc
        on tmc.nir_ano_17 = ibr.ben_nir_psa
    where ipr.pha_atc_lib in (
        'DEXAMETHASONE',
        'PREDNISOLONE',
        'METHYLPREDNISOLONE'
    )
    -- exclude non-injectable formulations
    and (
        ipr.pha_frm_lib not in ('COLLYRE', 'COMPRIME', 'IMPLANT')
        or ipr.pha_frm_lib is null
    )

    and ipr.pha_prd_lib1 not like '%COMPRIME%'
    and ipr.pha_prd_lib1 not like '%COLLYRE%'
    and ipr.pha_prd_lib1 not like '%COMPTE-GOUTTE%'
    and ipr.pha_prd_lib1 not like '%DECTANCYL%'
    and ipr.pha_prd_lib1 not like '%DEPO-MEDROL%'
)
-- pred/dexa status indicate first prescription given.
select
    participant_id,
    max(case
        when rn = 1 and presc_name = 'DEXAMETHASONE' then 1
        else 0
    end) as dexa_status,
    max(case
        when rn = 1 and presc_name like '%PREDNISOLONE' then 1
        else 0
    end) as pred_status,
    min(presc_date) as first_presc_date,
    max(presc_date) as last_presc_date
from steroid_prescriptions
group by participant_id
order by
	participant_id,
    dexa_status desc,
    pred_status desc;
    
-- This is a very simplified way to classify the exposure (effectively we're assuming fixed exposure).


-- SURVIVAL OUTCOME DATA, containing covariates, and dates of all relevant survival events.
-- Since we don't have remission data I'm only considering the first infection/relapse dates 30 days after diagnosis.
    
with patient_visits as (
    select
        ibr.ben_nir_psa,
        ibr.ben_nai_ann,
        ibr.ben_nai_moi,
        ibr.ben_sex_cod,
        ibr.ben_dcd_dte,
        tma.cdc_act,
        tmc.rsa_num,
        tmb.dgn_pal,
        tmb.dgn_rel,
        tmd.ass_dgn,
        tmc.exe_soi_dtd,
        min(tmc.exe_soi_dtd) over (
            partition by ibr.ben_nir_psa
        ) as first_visit_dtd,
        max(tmc.exe_soi_dtd) over (
            partition by ibr.ben_nir_psa
        ) as last_visit_dtd
    from t_mco_c tmc
    inner join ir_ben_r ibr
        on ibr.ben_nir_psa = tmc.nir_ano_17
    inner join t_mco_a tma
    	on tma.rsa_num = tmc.rsa_num 
    inner join t_mco_b tmb
        on tmb.rsa_num = tmc.rsa_num
    inner join t_mco_d tmd
        on tmd.rsa_num = tmc.rsa_num
),
-- first infection outcome
infections as (
    select distinct on (ben_nir_psa)
        ben_nir_psa,
        exe_soi_dtd as infection_date

    from patient_visits

    where (
        dgn_pal like 'A%'
        or dgn_rel like 'A%'
        or ass_dgn like 'A%'
        or dgn_pal like 'B%'
        or dgn_rel like 'B%'
        or ass_dgn like 'B%'
    )
    and exe_soi_dtd >= first_visit_dtd + interval '30 days'
    and dgn_pal is distinct from 'C910'

    order by ben_nir_psa, exe_soi_dtd, rsa_num
),
-- first relapse outcome
relapses as (
    select distinct on (ben_nir_psa)
        ben_nir_psa,
        exe_soi_dtd as relapse_date

    from patient_visits

    where dgn_pal = 'C910'
      and exe_soi_dtd >= first_visit_dtd + interval '30 days'
      and not (
          (
              dgn_pal like 'Z85%'
              or dgn_rel like 'Z85%'
              or ass_dgn like 'Z85%'
              or dgn_pal like 'Z08%'
              or dgn_rel like 'Z08%'
              or ass_dgn like 'Z08%'
          )
          and (
              dgn_pal = 'C910'
              or dgn_rel = 'C910'
              or ass_dgn = 'C910'
          )
      )

    order by ben_nir_psa, exe_soi_dtd, rsa_num
),
-- transplantation outcome
transplants as (
	select distinct on (ben_nir_psa)
        ben_nir_psa,
        exe_soi_dtd as transplant_date
    
    from patient_visits
    
    where cdc_act = 'FELF009'
    
    order by ben_nir_psa, exe_soi_dtd, rsa_num
),
-- death outcome
deaths as (
    select distinct on (ben_nir_psa)
        ben_nir_psa,
        ben_dcd_dte as death_date

    from patient_visits

    where ben_dcd_dte is not null

    order by ben_nir_psa, ben_dcd_dte, rsa_num
),
-- first/last visit
firstlastvisits as (
    select distinct on (ben_nir_psa)
        ben_nir_psa,
        first_visit_dtd as first_visit_date,
        last_visit_dtd as last_visit_date

    from patient_visits

    order by ben_nir_psa, last_visit_dtd desc, rsa_num
),
-- all patients
all_patients as (
    select distinct 
    	ben_nir_psa,
    	ben_nai_ann,
    	ben_nai_moi,
    	ben_sex_cod
    from patient_visits
)
select
    p.ben_nir_psa as patient_id,
    p.ben_nai_ann as birth_year,
    p.ben_nai_moi as birth_month,
    p.ben_sex_cod as sex,
    l.first_visit_date,
    i.infection_date,
    r.relapse_date,
    t.transplant_date,
    l.last_visit_date,
    d.death_date
from all_patients p
left join infections i
    on p.ben_nir_psa = i.ben_nir_psa
left join relapses r
    on p.ben_nir_psa = r.ben_nir_psa
left join transplants t
	on p.ben_nir_psa = t.ben_nir_psa
left join deaths d
    on p.ben_nir_psa = d.ben_nir_psa
left join firstlastvisits l
    on p.ben_nir_psa = l.ben_nir_psa
order by l.first_visit_date asc, l.last_visit_date;




-- Other Analysis

-- Find most frequent chemotherapy prescriptions, allowing duplicate prescriptions
select
    ipr.pha_atc_lib as presc_name,
    ipr.pha_atc_cla as atc_code,
    count(ipr.pha_atc_lib) as frequency
from er_prs_f epf
inner join ir_ben_r ibr
    on ibr.ben_nir_psa = epf.ben_nir_psa
inner join er_pha_f ephf
    on epf.cle_tec_jnt = ephf.cle_tec_jnt
inner join ir_pha_r ipr
    on ephf.pha_prs_ide = ipr.pha_prs_ide
inner join t_mco_c tmc
    on tmc.nir_ano_17 = ibr.ben_nir_psa
where (ipr.pha_atc_cla like 'L01%'
        or ipr.pha_atc_cla like 'L03%'
        or ipr.pha_atc_cla like 'H02%'
		)
and (ipr.pha_prd_lib1 like '%COMPRIME%')
-- and ibr.ben_nai_ann > '2010'
group by ipr.pha_atc_lib, ipr.pha_atc_cla
order by frequency desc;

-- Find most frequent chemotherapy prescriptions, counting only distinct prescriptions per patient, and excluding patients with other forms of cancer
with dist_presc as(
	select distinct
		ibr.ben_nir_psa as patient_id,
	    ipr.pha_atc_lib as presc_name,
	    ipr.pha_atc_cla as atc_code
	from ir_ben_r ibr
	inner join t_mco_c tmc
	on ibr.ben_nir_psa = tmc.nir_ano_17
	inner join t_mco_d tmd
	on tmc.rsa_num = tmd.rsa_num
	inner join t_mco_b tmb
	on tmc.rsa_num = tmb.rsa_num
	inner join er_prs_f epf
	on epf.ben_nir_psa = ibr.ben_nir_psa
	inner join er_pha_f ephf
	on ephf.cle_tec_jnt = epf.cle_tec_jnt
	inner join ir_pha_r ipr 
	on ipr.pha_prs_ide = ephf.pha_prs_ide
	where (
		(tmb.dgn_pal not like 'C%' or tmb.dgn_pal = 'C910') and
		(tmb.dgn_rel not like 'C%' or tmb.dgn_rel = 'C910') and
		(tmd.ass_dgn not like 'C%' or tmd.ass_dgn = 'C910') and
		(ipr.pha_atc_cla like 'L01%'
        or ipr.pha_atc_cla like 'L03%'
        or ipr.pha_atc_cla like 'H02%')
		)
	)
select presc_name,
	   atc_code,
	   count(presc_name) as frequency
from dist_presc
group by presc_name, atc_code
order by frequency desc;

-- Remission visits: all patients with a confirmed remission visit based on ICD-10
	select ibr.ben_nir_psa, tmc.rsa_num, tmb.dgn_pal, tmb.dgn_rel, tmd.ass_dgn, tmc.exe_soi_dtd as remission_date
	from t_mco_c tmc 
	inner join ir_ben_r ibr
		on ibr.ben_nir_psa = tmc.nir_ano_17 
	inner join t_mco_b tmb
		on tmb.rsa_num = tmc.rsa_num
	inner join t_mco_d tmd
		on tmd.rsa_num = tmc.rsa_num
	where (dgn_pal like 'Z85%' or dgn_rel like 'Z85%' or ass_dgn like 'Z85%' or dgn_pal like 'Z08%' or dgn_rel like 'Z08%' or ass_dgn like 'Z08%')
		and (dgn_pal = 'C910' or dgn_rel = 'C910' or ass_dgn = 'C910')
	order by rsa_num asc;
	
/* Note there are only 943/20000 patients with confirmed remissions in this table. As remission is usually coded 
 * using a fifth ICD-10 character, it is unlikely that this approach reflects all patients in remission.
 */

/* Print all prescriptions for intravenous/intrathecal dexamethasone or prednisone 

select distinct ibr.ben_nir_psa as participant_id, 
				ibr.ben_nai_ann as birth_year,
	   			epf.cle_tec_jnt as claim_id, 
	   			epf.exe_soi_dtd as presc_date, 
	   			ipr.pha_atc_cla as presc_code,
	   			ipr.pha_atc_lib as presc_name, 
	   			min(tmc.exe_soi_dtd) over (partition by ibr.ben_nir_psa) as first_visit_dtd,
	   			ipr.pha_prd_lib1 as presc_info
from er_prs_f epf
inner join ir_ben_r ibr 
	on ibr.ben_nir_psa = epf.ben_nir_psa 
inner join er_pha_f ephf
	on epf.cle_tec_jnt = ephf.cle_tec_jnt
inner join ir_pha_r ipr
	on ephf.pha_prs_ide = ipr.pha_prs_ide
inner join t_mco_c tmc
	on tmc.nir_ano_17 = ibr.ben_nir_psa
	-- dexamethasone and prednisolone only
where (ipr.pha_atc_lib = 'DEXAMETHASONE' or (ipr.pha_atc_lib = 'PREDNISOLONE' or (ipr.pha_atc_lib = 'METHYLPREDNISOLONE'))) 
    -- filtering out all non-injection based prescriptions
	and (ipr.pha_frm_lib not in ('COLLYRE', 'COMPRIME', 'IMPLANT') or ipr.pha_frm_lib is null)
	and (ipr.pha_prd_lib1 not like '%COMPRIME%' and ipr.pha_prd_lib1 not like '%COLLYRE%' and ipr.pha_prd_lib1 not like '%COMPTE-GOUTTES%')
	-- the following are excluded, since they can not be administered intravenously or intrathecally:
	and (ipr.pha_prd_lib1 not like '%DECTANCYL%')
	and (ipr.pha_prd_lib1 not like '%DEPO-MEDROL%')
--	and (ibr.ben_nai_ann >= '1999')
order by ibr.ben_nir_psa, epf.exe_soi_dtd asc;
*/



-- Select patients using both oral 6MP and MTX prescriptions

/*with combination_patients as (
	select distinct ibr.ben_nir_psa as participant_id
	from er_prs_f epf
	inner join ir_ben_r ibr 
		on ibr.ben_nir_psa = epf.ben_nir_psa 
	inner join er_pha_f ephf
		on epf.cle_tec_jnt = ephf.cle_tec_jnt
	inner join ir_pha_r ipr
		on ephf.pha_prs_ide = ipr.pha_prs_ide
	inner join t_mco_c tmc
		on tmc.nir_ano_17 = ibr.ben_nir_psa
	where ipr.pha_atc_lib in ('METHOTREXATE', 'MERCAPTOPURINE')
	    and ipr.pha_prd_lib1 not like '%INJECT%'
	 group by ibr.ben_nir_psa, ipr.pha_atc_lib
	 having count(ipr.pha_atc_lib) = 2
	 )*/
 
 -- 339 participants using both 6MP and MTX orally.
 -- 105 participants also have required IV prescriptions.
 -- This leaves barely anyone left in the dexamethasone treatment group (8). Thus I'm going to relax the base medication requirements.


