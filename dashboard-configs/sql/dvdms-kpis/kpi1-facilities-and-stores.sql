-- KPI 1: Facilities and Stores
WITH
  -- The dashboard Date filter, with today (IST) as the fallback when it is left
  -- blank, so the card still returns a result instead of refusing to run. The
  -- optional-clause brackets below are what make the parameter optional; every date
  -- reference in this query must read this CTE, because one direct use of the
  -- variable anywhere -- comments included -- makes Metabase demand a value again.
  params AS (
    SELECT
      COALESCE(MAX(d), (NOW() AT TIME ZONE 'Asia/Kolkata')::DATE) AS report_date
    FROM
      (
        SELECT
          NULL::DATE AS d
        [[UNION ALL SELECT {{report_date}}::DATE]]
      ) supplied
  ),
  -- The reporting day, in IST. day_end is the exclusive upper bound, so every window
  -- below ends at midnight IST after the selected date and the card is reproducible
  -- for any past date instead of drifting with NOW().
  bounds AS (
    SELECT
      (p.report_date)::TIMESTAMP AT TIME ZONE 'Asia/Kolkata' AS day_start,
      (p.report_date + 1)::TIMESTAMP AT TIME ZONE 'Asia/Kolkata' AS day_end
    FROM
      params p
  ),
  activity AS (
    -- Facility-scoped EMR writes in the last 30 days
    SELECT
      e.facility_id
    FROM
      emr_encounter e
      CROSS JOIN bounds b
    WHERE
      e.deleted = FALSE
      AND e.created_date >= b.day_end - INTERVAL '30 days'
      AND e.created_date < b.day_end
    UNION ALL
    SELECT
      l.facility_id
    FROM
      emr_medicationdispense md
      CROSS JOIN bounds b
      JOIN emr_facilitylocation l ON l.id = md.location_id
      AND l.deleted = FALSE
    WHERE
      md.deleted = FALSE
      AND md.created_date >= b.day_end - INTERVAL '30 days'
      AND md.created_date < b.day_end
    UNION ALL
    SELECT
      l.facility_id
    FROM
      emr_deliveryorder d
      CROSS JOIN bounds b
      JOIN emr_facilitylocation l ON l.id = d.destination_id
      AND l.deleted = FALSE
    WHERE
      d.deleted = FALSE
      AND d.created_date >= b.day_end - INTERVAL '30 days'
      AND d.created_date < b.day_end
    UNION ALL
    SELECT
      l.facility_id
    FROM
      emr_requestorder r
      CROSS JOIN bounds b
      JOIN emr_facilitylocation l ON l.id = r.destination_id
      AND l.deleted = FALSE
    WHERE
      r.deleted = FALSE
      AND r.created_date >= b.day_end - INTERVAL '30 days'
      AND r.created_date < b.day_end
  ),
  facility_activity AS (
    SELECT DISTINCT
      a.facility_id
    FROM
      activity a
  ),
  ddc AS (
    -- A DDC is any location that has dispensed; no model flags dispensing locations.
    -- Same derivation as KPI 2 - keep the two in sync.
    SELECT
      l.facility_id,
      md.location_id,
      MAX(COALESCE(md.when_handed_over, md.when_prepared, md.created_date)) AS last_dispense
    FROM
      emr_medicationdispense md
      CROSS JOIN bounds b
      JOIN emr_facilitylocation l ON l.id = md.location_id
      AND l.deleted = FALSE
    WHERE
      md.deleted = FALSE
      -- Cap at the reporting day so a later dispense cannot mark a DDC active
      AND COALESCE(md.when_handed_over, md.when_prepared, md.created_date) < b.day_end
      AND md.status NOT IN ('cancelled', 'entered_in_error', 'stopped', 'declined')
    GROUP BY
      l.facility_id,
      md.location_id
  ),
  ddc_counts AS (
    -- Facility-wide: a DDC is a location and locations carry no store mapping, so
    -- these counts are not narrowed by the store_id filter.
    SELECT
      d.facility_id,
      COUNT(*) AS total_ddc_count,
      COUNT(*) FILTER (
        WHERE
          d.last_dispense >= b.day_end - INTERVAL '7 days'
      ) AS active_ddc_count
    FROM
      ddc d
      CROSS JOIN bounds b
    GROUP BY
      d.facility_id
  )
SELECT
  f.name AS "FACILITY_NAME",
  dist.name AS "DISTRICT_NAME",
  inst.eaushadhi_institute_name AS "INSTITUTE_NAME",
  hf.hf_id AS "HOSPITAL_UNIQUE_ID",
  CASE
    WHEN fa.facility_id IS NULL THEN 'Inactive'
    ELSE 'Active'
  END AS "FACILITY_ACTIVE_STATUS",
  st.eaushadhi_store_id AS "STORE_ID",
  st.eaushadhi_store_name AS "STORE_NAME",
  -- eAushadhi's store type (sststrTypeName) is only read from the lookup API to group
  -- the store picker; the store mapping never persists it, so STORE_TYPE and
  -- PARENT_STORE_TYPE stay NULL until that mapping writes the type into meta.
  st.meta ->> 'sststrTypeName' AS "STORE_TYPE",
  CASE
    WHEN st.id IS NULL THEN NULL
    WHEN EXISTS (
      -- Indent raised
      SELECT
        1
      FROM
        care_dvdms_dvdmsoutwardrecordorder o
        JOIN care_dvdms_dvdmsrecordorder ro ON ro.id = o.record_order_id
      WHERE
        ro.institute_store_id = st.id
        AND o.deleted = FALSE
        AND o.status = 'submitted'
        AND o.modified_date >= b.day_end - INTERVAL '7 days'
        AND o.modified_date < b.day_end
    )
    OR EXISTS (
      -- Issue received; inward records with no outward_record can't be tied to a store
      SELECT
        1
      FROM
        care_dvdms_dvdmsinwardrecord i
        JOIN care_dvdms_dvdmsoutwardrecordorder o ON o.id = i.outward_record_id
        JOIN care_dvdms_dvdmsrecordorder ro ON ro.id = o.record_order_id
      WHERE
        ro.institute_store_id = st.id
        AND i.deleted = FALSE
        AND i.created_date >= b.day_end - INTERVAL '7 days'
        AND i.created_date < b.day_end
    ) THEN 'Active'
    ELSE 'Inactive'
  END AS "STORE_ACTIVE_STATUS",
  sp.eaushadhi_warehouse_id AS "PARENT_STORE_ID",
  sp.eaushadhi_warehouse_name AS "PARENT_STORE_NAME",
  st.meta ->> 'parentTypeName' AS "PARENT_STORE_TYPE",
  COALESCE(dc.active_ddc_count, 0) AS "ACTIVE_DDC_COUNT",
  COALESCE(dc.total_ddc_count - dc.active_ddc_count, 0) AS "INACTIVE_DDC_COUNT",
  COALESCE(dc.total_ddc_count, 0) AS "TOTAL_DDC_COUNT"
FROM
  facility_facility f
  CROSS JOIN bounds b
  LEFT JOIN abdm_healthfacility hf ON hf.facility_id = f.external_id
  AND hf.deleted = FALSE
  LEFT JOIN facility_activity fa ON fa.facility_id = f.id
  LEFT JOIN ddc_counts dc ON dc.facility_id = f.id
  LEFT JOIN care_dvdms_dvdmsinstitute inst ON inst.facility_id = f.id
  AND inst.deleted = FALSE
  -- One store / one supplier per institute is enforced in the UI, not in the
  -- database. LATERAL + LIMIT 1 keeps one row per facility, preferring the default.
  LEFT JOIN LATERAL (
    SELECT
      s2.id,
      s2.eaushadhi_store_id,
      s2.eaushadhi_store_name,
      s2.meta
    FROM
      care_dvdms_dvdmsstore s2
    WHERE
      s2.institute_id = inst.id
      AND s2.deleted = FALSE
    ORDER BY
      s2.is_default DESC,
      s2.id
    LIMIT
      1
  ) st ON TRUE
  LEFT JOIN LATERAL (
    SELECT
      p2.eaushadhi_warehouse_id,
      p2.eaushadhi_warehouse_name
    FROM
      care_dvdms_dvdmssupplier p2
    WHERE
      p2.institute_id = inst.id
      AND p2.deleted = FALSE
    ORDER BY
      p2.is_default DESC,
      p2.id
    LIMIT
      1
  ) sp ON TRUE
  -- District: walk UP the geo tree from the facility's own org by parent_id.
  -- Deliberately NOT geo_organization_cache. That cache is built as
  -- [*geo_organization.parent_cache, geo_organization.id] in facility.py, so when an
  -- org's own parent_cache is empty it collapses to just the leaf and every ancestor --
  -- the district included -- becomes unreachable. Observed on deployed data: a facility
  -- whose org sits at level_cache 2 had a one-element cache holding only the local_body.
  -- Walking parent_id needs no cache to be correct. ORDER BY hops takes the nearest
  -- district ancestor; the hops guard stops a cyclic tree from looping forever.
  LEFT JOIN LATERAL (
    WITH RECURSIVE up AS (
      SELECT
        o.id,
        o.parent_id,
        0 AS hops
      FROM
        emr_organization o
      WHERE
        o.id = f.geo_organization_id
        AND o.deleted = FALSE
      UNION ALL
      SELECT
        p.id,
        p.parent_id,
        u.hops + 1
      FROM
        up u
        JOIN emr_organization p ON p.id = u.parent_id
        AND p.deleted = FALSE
      WHERE
        u.hops < 10
    )
    SELECT
      o.name
    FROM
      up u
      JOIN emr_organization o ON o.id = u.id
    WHERE
      o.org_type = 'govt'
      AND o.metadata ->> 'govt_org_type' = 'district'
    ORDER BY
      u.hops
    LIMIT
      1
  ) dist ON TRUE
WHERE
  f.deleted = FALSE
  AND f.is_active = TRUE
  AND f.is_public = TRUE [[AND st.eaushadhi_store_id = {{store_id}}]]
  -- Optional: true keeps only facilities that have an active DVDMS institute mapping
  -- (inst is LEFT JOINed with deleted = FALSE, so a row here means a live mapping).
  -- false, or leaving the parameter unset, shows every facility. KPI 2-7 all INNER JOIN
  -- the institute, so they are already mapped-only and need no such switch.
  [[AND ({{institute_mapped}}::BOOLEAN IS NOT TRUE OR inst.id IS NOT NULL)]]
ORDER BY
  f.name;
