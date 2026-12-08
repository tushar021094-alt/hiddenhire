-- Preserve Workday as an explicit ATS source and include it in authenticity scoring.
-- This migration is intended for staging validation before any production rollout.

ALTER TABLE public.jobs
  DROP CONSTRAINT IF EXISTS jobs_source_type_check;

ALTER TABLE public.jobs
  ADD CONSTRAINT jobs_source_type_check
  CHECK (source_type IN ('native','greenhouse','ashby','lever','workable','workday','careerpage','other'));

CREATE OR REPLACE FUNCTION private.refresh_job_authenticity(target_job uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, private
AS $function$
DECLARE
  j record;
  company_verified boolean := false;
  recruiter_verified boolean := false;
  source_verified boolean := false;
  duplicate_count integer := 0;
  report_count integer := 0;
  moderation_issue_count integer := 0;
  score integer := 50;
  flags jsonb := '[]'::jsonb;
  signals jsonb := '[]'::jsonb;
  tier text := 'review';
  verified_job boolean := false;
  suspicious boolean := false;
BEGIN
  SELECT jobs.id, jobs.company_id, jobs.posted_by, jobs.source_type, jobs.title,
         jobs.description, jobs.salary_min, jobs.salary_max, jobs.location, jobs.application_url,
         companies.website, companies.verification_status
  INTO j
  FROM public.jobs
  LEFT JOIN public.companies ON companies.id = jobs.company_id
  WHERE jobs.id = target_job;

  IF NOT FOUND THEN
    DELETE FROM public.job_authenticity WHERE job_id = target_job;
    RETURN;
  END IF;

  company_verified := COALESCE(j.verification_status = 'verified', false);
  recruiter_verified := EXISTS (
    SELECT 1 FROM public.verification_records vr
    WHERE vr.profile_id = j.posted_by
      AND vr.verification_type = 'recruiter_verification'
      AND vr.status = 'approved'
  ) OR EXISTS (
    SELECT 1 FROM public.employer_profiles ep
    WHERE ep.profile_id = j.posted_by AND ep.recruiter_verified = true
  );
  source_verified := lower(coalesce(j.source_type, '')) IN
    ('greenhouse','lever','ashby','workable','workday','careerpage','companydiscovery','native');

  SELECT count(*) INTO duplicate_count
  FROM public.jobs other
  WHERE other.id <> j.id AND other.status = 'published'
    AND other.company_id = j.company_id AND j.company_id IS NOT NULL
    AND lower(regexp_replace(coalesce(other.title,''), '\s+', '', 'g')) =
        lower(regexp_replace(coalesce(j.title,''), '\s+', '', 'g'))
    AND lower(coalesce(other.location,'')) = lower(coalesce(j.location,''));

  SELECT count(*) INTO report_count FROM public.reports r WHERE r.job_id = j.id;
  SELECT count(*) INTO moderation_issue_count
  FROM public.moderation_events me
  WHERE me.job_id = j.id AND me.action IN ('reject','suspend','flag','escalate');

  IF source_verified THEN score := score + 20; signals := signals || jsonb_build_array('trusted job source'); END IF;
  IF company_verified THEN score := score + 18; signals := signals || jsonb_build_array('company verified'); END IF;
  IF recruiter_verified THEN score := score + 12; signals := signals || jsonb_build_array('recruiter verified'); END IF;

  IF nullif(trim(coalesce(j.website,'')), '') IS NOT NULL THEN
    score := score + 5; signals := signals || jsonb_build_array('company website available');
  ELSIF lower(coalesce(j.source_type,'')) = 'native' THEN
    score := score - 5; flags := flags || jsonb_build_array('company website not provided');
  END IF;

  IF nullif(trim(coalesce(j.application_url,'')), '') IS NULL OR j.application_url = '#' THEN
    score := score - 20; flags := flags || jsonb_build_array('application destination is missing');
  END IF;

  IF nullif(trim(coalesce(j.title,'')), '') IS NULL THEN
    score := score - 15; flags := flags || jsonb_build_array('job title is missing');
  END IF;

  IF lower(coalesce(j.source_type,'')) <> 'native' AND nullif(trim(coalesce(j.location,'')), '') IS NULL THEN
    score := score - 10; flags := flags || jsonb_build_array('job location is incomplete');
  END IF;

  IF length(trim(coalesce(j.description,''))) < 180 THEN
    score := score - 8; flags := flags || jsonb_build_array('job description is unusually short');
  END IF;

  IF j.salary_min IS NOT NULL AND j.salary_max IS NOT NULL AND j.salary_min > j.salary_max THEN
    score := score - 18; flags := flags || jsonb_build_array('salary range is inconsistent');
  END IF;

  IF duplicate_count >= 3 THEN
    score := score - least(18, 6 + ((duplicate_count - 3) * 3));
    flags := flags || jsonb_build_array('similar posting pattern detected');
  END IF;

  IF report_count > 0 THEN
    score := score - least(25, report_count * 10);
    flags := flags || jsonb_build_array(report_count::text || ' candidate report' || CASE WHEN report_count = 1 THEN '' ELSE 's' END);
  END IF;

  IF moderation_issue_count > 0 THEN
    score := score - least(30, moderation_issue_count * 15);
    flags := flags || jsonb_build_array('moderation history requires review');
  END IF;

  suspicious := lower(coalesce(j.description,'')) ~
    '(registration[[:space:]]+fee|pay[[:space:]]+(a[[:space:]]+)?fee|security[[:space:]]+deposit|whatsapp[[:space:]]+only|telegram[[:space:]]+only|guaranteed[[:space:]]+(job|placement)|crypto(currency)?[[:space:]]+(payment|deposit)|buy[[:space:]]+(a[[:space:]]+)?course)';
  IF suspicious THEN
    score := score - 30; flags := flags || jsonb_build_array('suspicious payment or contact language');
  END IF;

  score := greatest(0, least(100, score));

  IF score >= 85 AND
     ((company_verified AND recruiter_verified) OR (source_verified AND nullif(trim(coalesce(j.website,'')), '') IS NOT NULL))
     AND jsonb_array_length(flags) = 0 THEN
    verified_job := true; tier := 'verified';
  ELSIF score >= 72 THEN
    tier := 'likely_authentic'; signals := signals || jsonb_build_array('no major authenticity conflict detected');
  ELSIF score >= 52 THEN
    tier := 'review'; signals := signals || jsonb_build_array('additional verification recommended');
  ELSE
    tier := 'caution'; signals := signals || jsonb_build_array('candidate caution recommended');
  END IF;

  INSERT INTO public.job_authenticity
    (job_id, score, tier, verified_job, verified_company, verified_recruiter, source_verified,
     duplicate_count, report_count, moderation_issue_count, flags, signals, updated_at)
  VALUES
    (j.id, score, tier, verified_job, company_verified, recruiter_verified, source_verified,
     duplicate_count, report_count, moderation_issue_count, flags, signals, now())
  ON CONFLICT (job_id) DO UPDATE SET
    score=excluded.score, tier=excluded.tier, verified_job=excluded.verified_job,
    verified_company=excluded.verified_company, verified_recruiter=excluded.verified_recruiter,
    source_verified=excluded.source_verified, duplicate_count=excluded.duplicate_count,
    report_count=excluded.report_count, moderation_issue_count=excluded.moderation_issue_count,
    flags=excluded.flags, signals=excluded.signals, updated_at=now();
END;
$function$;

REVOKE ALL ON FUNCTION private.refresh_job_authenticity(uuid) FROM public, anon, authenticated;

-- Backfill only rows with a Workday-prefixed external ID and a matching active
-- Workday company source. Do not infer recruiter ownership or rewrite application URLs.
UPDATE public.jobs j
SET source_type = 'workday',
    updated_at = now()
WHERE j.source_type = 'other'
  AND j.external_job_id LIKE 'workday-%'
  AND EXISTS (
    SELECT 1
    FROM public.company_sources cs
    WHERE cs.company_id = j.company_id
      AND cs.provider = 'workday'
      AND cs.status = 'active'
      AND cs.identifier IS NOT NULL
  );

-- Recalculate both TrustGuard materialized scores after the source classification change.
DO $$
DECLARE
  job_row record;
BEGIN
  FOR job_row IN SELECT id FROM public.jobs LOOP
    PERFORM private.refresh_job_authenticity(job_row.id);
    PERFORM private.refresh_job_safety_risk(job_row.id);
  END LOOP;
END;
$$;
