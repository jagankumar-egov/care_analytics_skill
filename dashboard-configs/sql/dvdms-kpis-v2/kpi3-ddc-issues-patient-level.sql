

-- KPI 3: Active DDC Issues (Patient Level)
WITH
  -- PARAMETERS -- all optional, each with a default:
  --   dispense_date blank -> today in Asia/Kolkata
  --   store_id      blank -> every facility with a live institute mapping;
  --                 a MAIN store id -> that facility alone
  --   row_offset    blank -> 0  (page size is fixed at 1000, not a parameter)
  -- The [[ ]] brackets are what make a parameter optional. Nothing below may name a
  -- variable outside one of these blocks -- comments included -- or Metabase marks it
  -- required again and the default never applies.
  params AS (
    SELECT
      COALESCE(MAX(d), (NOW() AT TIME ZONE 'Asia/Kolkata')::DATE) AS dispense_date
    FROM
      (
        SELECT
          NULL::DATE AS d
        [[UNION ALL SELECT {{dispense_date}}::DATE]]
      ) supplied
  ),
  -- The reporting day as a half-open timestamp range, so the date comparisons below
  -- are ranges over a column instead of a function wrapped around one.
  win AS (
    SELECT
      p.dispense_date AS report_date,
      (p.dispense_date)::TIMESTAMP AT TIME ZONE 'Asia/Kolkata' AS t0,
      (p.dispense_date + 1)::TIMESTAMP AT TIME ZONE 'Asia/Kolkata' AS t1
    FROM
      params p
  ),
  -- Paging. The page size is fixed at 1000 here and is deliberately NOT a
  -- parameter, so a caller cannot widen it; only the offset is exposed. OFFSET
  -- without a stable sort repeats and skips rows between pages, so every ORDER BY
  -- below ends on a unique tiebreaker.
  page AS (
    SELECT
      1000::BIGINT AS lim,
      COALESCE(MAX(off), 0)::BIGINT AS off
    FROM
      (
        SELECT
          NULL::BIGINT AS off
        [[UNION ALL SELECT {{row_offset}}::BIGINT]]
      ) supplied
  ),
  -- Facility scope, resolved ONCE and before any scan -- this is the whole point of
  -- the rewrite. Two rules, in order:
  --   1. a store id names ONE facility, and only through its MAIN (is_default)
  --      store; a sub-store id matches no facility and the card comes back empty.
  --   2. no store id -> every facility that has a live DVDMS institute mapping.
  --      The join to the institute is INNER, so an unmapped facility is never in
  --      scope and no card can return its data by default.
  scope AS (
    SELECT
      f.id AS facility_id,
      i.id AS institute_id
    FROM
      facility_facility f
      JOIN care_dvdms_dvdmsinstitute i ON i.facility_id = f.id
      AND i.deleted = FALSE
    WHERE
      f.deleted = FALSE
      AND f.is_active = TRUE
      AND f.is_public = TRUE
      [[AND i.id IN (
        SELECT
          s.institute_id
        FROM
          care_dvdms_dvdmsstore s
        WHERE
          s.deleted = FALSE
          AND s.is_default = TRUE
          AND s.eaushadhi_store_id = {{store_id}}
      )]]
  ),
  -- Every location of every facility in scope. emr_facilitylocation.facility_id and
  -- emr_medicationdispense.location_id are both indexed, so this CTE is what lets the
  -- scans below use an index instead of reading the whole table.
  scope_loc AS (
    SELECT
      l.id,
      l.facility_id,
      l.name
    FROM
      emr_facilitylocation l
      JOIN scope sc ON sc.facility_id = l.facility_id
    WHERE
      l.deleted = FALSE
  )
SELECT
  st.eaushadhi_store_id AS "STORE_ID",
  st.eaushadhi_store_name AS "STORE_NAME",
  -- The store mapping DOES persist eAushadhi's store type, under meta.sststrTypeName
  -- (written by storeMeta() in care_dvdms_fe's DvdmsConfigurePage). There is no
  -- 'store_type' key in meta -- reading one is why this column came back empty.
  st.meta ->> 'sststrTypeName' AS "STORE_TYPE",
  -- The DDC counter the dispense happened at, as in KPI 2
  l.name AS "DDC_NAME",
  f.name AS "FACILITY_NAME",
  mrp.meta ->> 'eaushadhi_prescription_id' AS "PRESCRIPTION_ID",
  (MIN(COALESCE(mr.authored_on, mrp.created_date)) AT TIME ZONE 'Asia/Kolkata')::DATE AS "PRESCRIPTION_DATE",
  (COALESCE(md.when_handed_over, md.when_prepared, md.created_date) AT TIME ZONE 'Asia/Kolkata')::DATE AS "DISPENSE_DATE",
  uhid.value AS "PATIENT_UHID",
  ab.abha_number AS "ABHA_ID",
  p.gender AS "PATIENT_GENDER",
  -- Completed years AT THE TIME OF THE DISPENSE, not today, so a report run for a past
  -- date stays stable. Mirrors Patient.age in care/emr/models/patient.py: start at
  -- date_of_birth, else 1 Jan of year_of_birth; stop at date of death if there is one
  -- (LEAST ignores NULLs, so a living patient just uses the dispense date). NULL when
  -- neither date_of_birth nor year_of_birth is recorded.
  EXTRACT(
    YEAR
    FROM
      AGE(
        LEAST(
          (COALESCE(md.when_handed_over, md.when_prepared, md.created_date) AT TIME ZONE 'Asia/Kolkata')::DATE,
          (p.deceased_datetime AT TIME ZONE 'Asia/Kolkata')::DATE
        ),
        COALESCE(p.date_of_birth, MAKE_DATE(p.year_of_birth, 1, 1))
      )
  )::INT AS "PATIENT_AGE",
  -- Dispense lines; the same drug dispensed twice counts as two items
  COUNT(*) AS "NUMBER_OF_ITEMS"
FROM
  emr_medicationdispense md
  JOIN scope_loc l_s ON l_s.id = md.location_id
  JOIN emr_facilitylocation l ON l.id = l_s.id
  JOIN facility_facility f ON f.id = l_s.facility_id
  JOIN scope sc ON sc.facility_id = f.id
  JOIN care_dvdms_dvdmsinstitute inst ON inst.id = sc.institute_id
  AND inst.deleted = FALSE
  -- STORE_ID, STORE_NAME and STORE_TYPE come from the store mapped to the DISPENSING
  -- LOCATION, not from the institute's default store -- same rule as KPI 2.
  -- care_dvdms_dvdmsstore is UNIQUE on (institute, location) WHERE deleted = FALSE,
  -- so this matches at most one row; no LATERAL + LIMIT 1 is needed to hold the
  -- fan-out at one.
  -- LEFT, not INNER, on purpose: a DDC that dispensed but has no store mapping must
  -- still appear. An INNER join would silently drop its rows, understating exactly
  -- what this card reports. Those rows carry a NULL STORE_ID.
  LEFT JOIN care_dvdms_dvdmsstore st
    ON st.location_id = md.location_id
    AND st.institute_id = inst.id
    AND st.deleted = FALSE
  -- Kept so the dispenses counted here are the same rows KPI 4 lists
  JOIN emr_inventoryitem ii ON ii.id = md.item_id
  AND ii.deleted = FALSE
  JOIN emr_product pr ON pr.id = ii.product_id
  AND pr.deleted = FALSE
  JOIN emr_patient p ON p.id = md.patient_id
  AND p.deleted = FALSE
  LEFT JOIN emr_medicationrequest mr ON mr.id = md.authorizing_request_id
  AND mr.deleted = FALSE
  LEFT JOIN emr_medicationrequestprescription mrp ON mrp.id = mr.prescription_id
  AND mrp.deleted = FALSE
  LEFT JOIN abdm_abhanumber ab ON ab.patient_id = p.id
  AND ab.deleted = FALSE
  -- UHID: identifier whose config display is "UHID", as get_patient_uhid in care_radiology.
  -- Read from PatientIdentifier, which backs both Patient.instance_identifiers and
  -- Patient.facility_identifiers, so a UHID configured for the facility is found too
  LEFT JOIN LATERAL (
    SELECT
      pi.value
    FROM
      emr_patientidentifier pi
      JOIN emr_patientidentifierconfig c ON c.id = pi.config_id
    WHERE
      pi.patient_id = p.id
      AND pi.deleted = FALSE
      AND pi.value <> ''
      AND LOWER(c.config ->> 'display') = 'uhid'
      AND (
        c.facility_id IS NULL
        OR c.facility_id = f.id
      )
    ORDER BY
      c.facility_id NULLS FIRST
    LIMIT
      1
  ) uhid ON TRUE
WHERE
  md.deleted = FALSE
  AND md.status NOT IN ('cancelled', 'entered_in_error', 'stopped', 'declined')
  -- Half-open range on the dispense timestamp; same rows as the old ::DATE test.
  AND COALESCE(md.when_handed_over, md.when_prepared, md.created_date) >= (SELECT t0 FROM win)
  AND COALESCE(md.when_handed_over, md.when_prepared, md.created_date) < (SELECT t1 FROM win)
  -- Optional: the DDC counter, matched by name as in KPI 7
  [[AND l.name = {{location_name}}]]
-- One row per prescription per DDC; dispenses with no prescription are grouped per
-- patient. A prescription filled at two counters therefore yields two rows.
GROUP BY
  st.eaushadhi_store_id,
  st.eaushadhi_store_name,
  st.meta,
  -- l.id and f.id are the PKs, so l.name and f.name come along by functional dependency
  l.id,
  f.id,
  mrp.id,
  p.id,
  uhid.value,
  ab.abha_number,
  (COALESCE(md.when_handed_over, md.when_prepared, md.created_date) AT TIME ZONE 'Asia/Kolkata')::DATE
ORDER BY
  MAX(COALESCE(md.when_handed_over, md.when_prepared, md.created_date)) DESC,
  mrp.id DESC,
  p.id,
  l.id
LIMIT
  (SELECT lim FROM page)
OFFSET
  (SELECT off FROM page);
