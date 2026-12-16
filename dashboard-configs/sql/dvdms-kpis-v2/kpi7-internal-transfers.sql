-- KPI 7: Internal Transfers
WITH
  -- PARAMETERS -- all optional, each with a default:
  --   transfer_date blank -> today in Asia/Kolkata
  --   store_id      blank -> every facility with a live institute mapping;
  --                 a MAIN store id -> that facility alone
  --   row_offset    blank -> 0  (page size is fixed at 1000, not a parameter)
  -- The [[ ]] brackets are what make a parameter optional. Nothing below may name a
  -- variable outside one of these blocks -- comments included -- or Metabase marks it
  -- required again and the default never applies.
  params AS (
    SELECT
      COALESCE(MAX(d), (NOW() AT TIME ZONE 'Asia/Kolkata')::DATE) AS transfer_date
    FROM
      (
        SELECT
          NULL::DATE AS d
        [[UNION ALL SELECT {{transfer_date}}::DATE]]
      ) supplied
  ),
  -- The reporting day as a half-open timestamp range, so the date comparisons below
  -- are ranges over a column instead of a function wrapped around one.
  win AS (
    SELECT
      p.transfer_date AS report_date,
      (p.transfer_date)::TIMESTAMP AT TIME ZONE 'Asia/Kolkata' AS t0,
      (p.transfer_date + 1)::TIMESTAMP AT TIME ZONE 'Asia/Kolkata' AS t1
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
  ),
  -- NOTE: the ledger CTEs below deliberately mirror
  -- care/emr/resources/inventory/inventory_item/sync_inventory_item.py, which is what
  -- computes emr_inventoryitem.net_content. Do NOT add `deleted = FALSE` filters or
  -- change the status predicates in isolation: current_stock is anchored on net_content,
  -- so any rule that differs from sync_inventory_item makes every stock_after wrong.
  stock_movements AS (
    -- Deliveries into a location
    SELECT
      o.destination_id AS location_id,
      pr.product_knowledge_id,
      COALESCE(sd.supplied_item_quantity, 0) AS quantity,
      sd.created_date AS moved_at,
      'delivery_in' AS movement,
      sd.id AS ref_id
    FROM
      emr_supplydelivery sd
      JOIN emr_deliveryorder o ON o.id = sd.order_id
      LEFT JOIN emr_inventoryitem sii ON sii.id = sd.supplied_inventory_item_id
      JOIN emr_product pr ON pr.id = COALESCE(sd.supplied_item_id, sii.product_id)
    WHERE
      sd.deleted = FALSE
      AND sd.status = 'completed'
      AND sd.created_date >= (SELECT t0 FROM win)
      AND o.destination_id IN (SELECT id FROM scope_loc)
    UNION ALL
    -- Deliveries out of a location
    SELECT
      o.origin_id,
      pr.product_knowledge_id,
      -COALESCE(sd.supplied_item_quantity, 0),
      sd.created_date,
      'delivery_out',
      sd.id
    FROM
      emr_supplydelivery sd
      JOIN emr_deliveryorder o ON o.id = sd.order_id
      LEFT JOIN emr_inventoryitem sii ON sii.id = sd.supplied_inventory_item_id
      JOIN emr_product pr ON pr.id = COALESCE(sd.supplied_item_id, sii.product_id)
    WHERE
      sd.deleted = FALSE
      -- sync_inventory_item subtracts outgoing stock at in_progress AND completed,
      -- so net_content already reflects in-flight transfers out of the origin.
      AND sd.status IN ('in_progress', 'completed')
      AND o.origin_id IS NOT NULL
      AND sd.created_date >= (SELECT t0 FROM win)
      AND o.origin_id IN (SELECT id FROM scope_loc)
    UNION ALL
    -- Dispenses from a location
    SELECT
      md.location_id,
      pr.product_knowledge_id,
      -md.quantity,
      COALESCE(md.when_handed_over, md.when_prepared, md.created_date),
      'dispense',
      md.id
    FROM
      emr_medicationdispense md
      JOIN emr_inventoryitem ii ON ii.id = md.item_id
      JOIN emr_product pr ON pr.id = ii.product_id
    WHERE
      md.deleted = FALSE
      AND md.status NOT IN ('cancelled', 'entered_in_error', 'stopped', 'declined')
      AND COALESCE(md.when_handed_over, md.when_prepared, md.created_date) >= (SELECT t0 FROM win)
      AND md.location_id IN (SELECT id FROM scope_loc)
  ),
  current_stock AS (
    SELECT
      ii.location_id,
      pr.product_knowledge_id,
      SUM(ii.net_content) AS quantity
    FROM
      emr_inventoryitem ii
      JOIN emr_product pr ON pr.id = ii.product_id
    WHERE
      ii.deleted = FALSE
      AND ii.location_id IN (SELECT id FROM scope_loc)
    GROUP BY
      ii.location_id,
      pr.product_knowledge_id
  ),
  stock_ledger AS (
    -- Opening stock is not always recorded as a delivery, so instead of summing up from
    -- zero, start at today's stock and undo every movement after the row; that gives
    -- the location's stock just after the row's movement
    SELECT
      m.ref_id,
      m.movement,
      COALESCE(cs.quantity, 0) - COALESCE(
        SUM(m.quantity) OVER (
          PARTITION BY
            m.location_id,
            m.product_knowledge_id
          ORDER BY
            m.moved_at,
            m.movement,
            m.ref_id ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING
        ),
        0
      ) AS stock_after
    FROM
      stock_movements m
      LEFT JOIN current_stock cs ON cs.location_id = m.location_id
      AND cs.product_knowledge_id = m.product_knowledge_id
  )
SELECT
  st.eaushadhi_store_id AS "STORE_ID",
  (sd.created_date AT TIME ZONE 'Asia/Kolkata')::DATE AS "TRANSFER_DATE",
  -- Both sides are named as DVDMS names them, not as CARE does: each is the
  -- eaushadhi_store_name of the store that side's LOCATION is mapped to. NULL when
  -- that location has no store mapping -- a blank cell here means "unmapped", it does
  -- not mean the transfer did not happen. See the join below.
  fst.eaushadhi_store_name AS "FROM_STORE",
  tst.eaushadhi_store_name AS "TO_STORE",
  pk.name AS "PRODUCT",
  drug.name AS "DRUG_NAME",
  sd.supplied_item_quantity AS "QUANTITY",
  pr.batch ->> 'lot_number' AS "BATCH_NO",
  (pr.expiration_date AT TIME ZONE 'Asia/Kolkata')::DATE AS "EXPIRY",
  drug.eaushadhi_drug_id AS "DRUG_ID",
  NULLIF(drug.brand_id, '') AS "DRUG_BRAND_ID",
  slo.stock_after + COALESCE(sd.supplied_item_quantity, 0) AS "FROM_STORE_INVENTORY_STOCK_COUNT_BEFORE_TRANSACTION",
  slo.stock_after AS "FROM_STORE_INVENTORY_STOCK_COUNT_AFTER_TRANSACTION",
  sli.stock_after - COALESCE(sd.supplied_item_quantity, 0) AS "TO_STORE_INVENTORY_STOCK_COUNT_BEFORE_TRANSACTION",
  sli.stock_after AS "TO_STORE_INVENTORY_STOCK_COUNT_AFTER_TRANSACTION"
FROM
  emr_supplydelivery sd
  JOIN emr_deliveryorder o ON o.id = sd.order_id
  AND o.deleted = FALSE
  JOIN emr_facilitylocation fl ON fl.id = o.origin_id
  AND fl.deleted = FALSE
  -- A transfer: origin and destination both in the same facility
  JOIN emr_facilitylocation tl ON tl.id = o.destination_id
  AND tl.deleted = FALSE
  AND tl.facility_id = fl.facility_id
  JOIN facility_facility f ON f.id = fl.facility_id
  JOIN scope sc ON sc.facility_id = f.id
  JOIN care_dvdms_dvdmsinstitute inst ON inst.id = sc.institute_id
  AND inst.deleted = FALSE
  -- The facility's store (default first), as in KPI 1
  JOIN LATERAL (
    SELECT
      s2.eaushadhi_store_id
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
  -- The DVDMS store each SIDE of the transfer is mapped to, resolved from the
  -- location itself -- the same rule as KPI 2/3/4. care_dvdms_dvdmsstore is UNIQUE on
  -- (institute, location) WHERE deleted = FALSE, so each of these matches at most one
  -- row and neither can fan one transfer out into duplicate rows.
  -- LEFT, not INNER, on purpose: an unmapped location must not make the whole transfer
  -- vanish from the card. Its DVDMS name simply comes back NULL while the CARE
  -- location name beside it still identifies the side.
  LEFT JOIN care_dvdms_dvdmsstore fst
    ON fst.location_id = fl.id
    AND fst.institute_id = inst.id
    AND fst.deleted = FALSE
  LEFT JOIN care_dvdms_dvdmsstore tst
    ON tst.location_id = tl.id
    AND tst.institute_id = inst.id
    AND tst.deleted = FALSE
  LEFT JOIN emr_inventoryitem sii ON sii.id = sd.supplied_inventory_item_id
  AND sii.deleted = FALSE
  JOIN emr_product pr ON pr.id = COALESCE(sd.supplied_item_id, sii.product_id)
  AND pr.deleted = FALSE
  JOIN emr_productknowledge pk ON pk.id = pr.product_knowledge_id
  AND pk.deleted = FALSE
  LEFT JOIN stock_ledger slo ON slo.ref_id = sd.id
  AND slo.movement = 'delivery_out'
  LEFT JOIN stock_ledger sli ON sli.ref_id = sd.id
  AND sli.movement = 'delivery_in'
  -- Drug: the institute's mapping for the product, most used first (as _find_product_mapping)
  LEFT JOIN LATERAL (
    SELECT
      pm.eaushadhi_drug_id,
      dr.name,
      dr.brand_id
    FROM
      care_dvdms_dvdmsproductmapping pm
      JOIN care_dvdms_dvdmsdrug dr ON dr.id = pm.drug_id
    WHERE
      pm.institute_id = inst.id
      AND pm.product_knowledge_id = pr.product_knowledge_id
      AND pm.deleted = FALSE
    ORDER BY
      pm.usage_count DESC,
      pm.modified_date DESC
    LIMIT
      1
  ) drug ON TRUE
WHERE
  sd.deleted = FALSE
  AND sd.status = 'completed'
  -- Half-open range on sd.created_date, which is indexed, so this is the
  -- predicate that drives the scan rather than a filter applied after it.
  AND sd.created_date >= (SELECT t0 FROM win)
  AND sd.created_date < (SELECT t1 FROM win)
  -- Matches either side of the transfer. Both namespaces are accepted on purpose:
  -- FROM_STORE / TO_STORE now display the DVDMS store name, so filtering had to accept
  -- the value a reader can actually see on the card, while the CARE location names
  -- stay matchable so saved filters and older links keep working.
  [[AND {{location_name}} IN (fl.name, tl.name, fst.eaushadhi_store_name, tst.eaushadhi_store_name)]]
ORDER BY
  sd.created_date DESC,
  sd.id DESC
LIMIT
  (SELECT lim FROM page)
OFFSET
  (SELECT off FROM page);
