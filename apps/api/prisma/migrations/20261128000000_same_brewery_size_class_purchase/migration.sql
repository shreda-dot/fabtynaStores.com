CREATE OR REPLACE FUNCTION fn_purchase_empties_capture_available()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  target_owner_id TEXT;
  target_capacity INTEGER;
  available BIGINT;
BEGIN
  PERFORM 1 FROM purchases WHERE id = NEW."purchaseId" FOR UPDATE;
  PERFORM 1 FROM products p
   WHERE p.id IN (SELECT "productId" FROM purchase_lines WHERE "purchaseId" = NEW."purchaseId")
   ORDER BY p.id FOR UPDATE;
  SELECT "ownerId", capacity INTO target_owner_id, target_capacity
    FROM empties_types WHERE id = NEW."typeId" FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Empties type does not exist.'; END IF;

  IF target_capacity IS NULL THEN
    SELECT quantity INTO available FROM empties_balances
      WHERE "typeId" = NEW."typeId" FOR UPDATE;
    available := COALESCE(available, 0);
  ELSE
    PERFORM 1 FROM empties_types t
     WHERE t."ownerId" = target_owner_id AND t.kind = 'BOTTLE' AND t.capacity IS NOT NULL
     ORDER BY t.id FOR UPDATE;
    PERFORM 1 FROM empties_balances b
      JOIN empties_types t ON t.id = b."typeId"
     WHERE t."ownerId" = target_owner_id AND t.kind = 'BOTTLE' AND t.capacity IS NOT NULL
     ORDER BY b."typeId" FOR UPDATE OF b;
    SELECT COALESCE(SUM((COALESCE(b.quantity, 0)::bigint / t.capacity) * target_capacity), 0)
      INTO available
      FROM empties_types t
      LEFT JOIN empties_balances b ON b."typeId" = t.id
     WHERE t."ownerId" = target_owner_id AND t.kind = 'BOTTLE' AND t.capacity IS NOT NULL;
  END IF;
  IF available > 2147483647 THEN
    RAISE EXCEPTION 'Available same-brewery crate credit exceeds the supported range.';
  END IF;
  NEW."availableQuantity" := available::integer;
  NEW."capturedTxid" := txid_current();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION fn_validate_purchase_empties_receipt(purchase_id TEXT)
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
  purchase purchases%ROWTYPE;
BEGIN
  SELECT * INTO purchase FROM purchases WHERE id = purchase_id;
  IF NOT FOUND OR purchase."emptiesTrackingVersion" IS DISTINCT FROM 1 THEN RETURN; END IF;
  IF purchase.status = 'DRAFT' THEN
    IF EXISTS (SELECT 1 FROM purchase_empties_checks WHERE "purchaseId" = purchase_id)
       OR EXISTS (SELECT 1 FROM supplier_empties_events WHERE "purchaseId" = purchase_id)
       OR EXISTS (
         SELECT 1 FROM stock_movements sm JOIN purchase_lines l ON l.id = sm."purchaseLineId"
          WHERE l."purchaseId" = purchase_id
       ) THEN
      RAISE EXCEPTION 'A draft cannot commit purchase empties checks or events.';
    END IF;
    RETURN;
  END IF;
  IF purchase.status = 'VOIDED' THEN
    IF EXISTS (
      SELECT 1 FROM supplier_empties_events e
       WHERE e."purchaseId" = purchase_id AND e."reversesEntryId" IS NULL
         AND NOT EXISTS (SELECT 1 FROM supplier_empties_events x WHERE x."reversesEntryId" = e.id)
    ) THEN RAISE EXCEPTION 'A voided purchase must have all its empties events reversed.'; END IF;
    IF EXISTS (
      SELECT 1 FROM stock_movements sm JOIN purchase_lines l ON l.id = sm."purchaseLineId"
       WHERE l."purchaseId" = purchase_id AND sm."reversesEntryId" IS NULL
         AND NOT EXISTS (SELECT 1 FROM stock_movements r WHERE r."reversesEntryId" = sm.id)
    ) THEN RAISE EXCEPTION 'A voided purchase must have its stock movements reversed.'; END IF;
    RETURN;
  END IF;
  IF EXISTS (
    SELECT 1 FROM purchase_lines l
    LEFT JOIN purchase_empties_line_snapshots s ON s."purchaseLineId" = l.id
    WHERE l."purchaseId" = purchase_id AND (
      s."purchaseLineId" IS NULL
      OR (s.classification = 'RETURNABLE' AND NOT EXISTS (
        SELECT 1 FROM purchase_empties_requirements r WHERE r."purchaseLineId" = l.id
      ))
      OR (s.classification = 'NON_RETURNABLE' AND EXISTS (
        SELECT 1 FROM purchase_empties_requirements r WHERE r."purchaseLineId" = l.id
      ))
    )
  ) THEN RAISE EXCEPTION 'A purchase line is missing its empties classification or requirements.'; END IF;
  IF EXISTS (
    SELECT 1 FROM purchase_lines l
    LEFT JOIN stock_movements sm ON sm."purchaseLineId" = l.id AND sm."reversesEntryId" IS NULL
    WHERE l."purchaseId" = purchase_id AND (
      sm.id IS NULL OR sm.type <> 'PURCHASE' OR sm."productId" <> l."productId"
      OR sm."quantityUnits" <> l."quantityUnits" OR sm."unitCostKobo" <> l."unitCostKobo"
      OR EXISTS (SELECT 1 FROM stock_movements rev WHERE rev."reversesEntryId" = sm.id)
    )
  ) THEN RAISE EXCEPTION 'Each received purchase line needs its matching unreversed stock movement.'; END IF;
  IF EXISTS (
    SELECT 1 FROM supplier_empties_events e
     WHERE e."purchaseId" = purchase_id
       AND e."eventType" IN ('RETURNED_FOR_PURCHASE', 'SUPPLIED_FREE', 'PURCHASE_DEBT')
       AND e."reversesEntryId" IS NULL
       AND EXISTS (SELECT 1 FROM supplier_empties_events x WHERE x."reversesEntryId" = e.id)
  ) THEN RAISE EXCEPTION 'Purchase empties events can only be reversed when the purchase is voided.'; END IF;
  IF EXISTS (
    WITH required AS (
      SELECT r."typeId", SUM(r.quantity)::bigint AS quantity
        FROM purchase_empties_requirements r JOIN purchase_lines l ON l.id = r."purchaseLineId"
       WHERE l."purchaseId" = purchase_id
       GROUP BY r."typeId" HAVING SUM(r.quantity) > 0
    )
    SELECT 1 FROM required r FULL JOIN (
      SELECT * FROM purchase_empties_checks WHERE "purchaseId" = purchase_id
    ) c ON c."typeId" = r."typeId"
    WHERE r."typeId" IS NULL OR c."typeId" IS NULL
  ) THEN RAISE EXCEPTION 'Purchase empties checks must cover each required container type.'; END IF;
  IF EXISTS (
    WITH required AS (
      SELECT r."typeId", SUM(r.quantity)::bigint AS quantity,
             t."ownerId", t.capacity
        FROM purchase_empties_requirements r
        JOIN purchase_lines l ON l.id = r."purchaseLineId"
        JOIN empties_types t ON t.id = r."typeId"
       WHERE l."purchaseId" = purchase_id
       GROUP BY r."typeId", t."ownerId", t.capacity
       HAVING SUM(r.quantity) > 0
    ), size_owner_credit AS (
      SELECT r."ownerId", MIN(c."availableQuantity"::bigint / r.capacity::bigint) AS crates
        FROM required r
        JOIN purchase_empties_checks c
          ON c."purchaseId" = purchase_id AND c."typeId" = r."typeId"
       WHERE r.capacity IS NOT NULL
       GROUP BY r."ownerId"
    ), size_targets AS (
      SELECT r."typeId", r."ownerId", r.capacity, r.quantity,
             r.quantity / r.capacity::bigint AS required_crates,
             COALESCE(SUM(r.quantity / r.capacity::bigint) OVER (
               PARTITION BY r."ownerId" ORDER BY r."typeId"
               ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
             ), 0) AS prior_crates,
             c.crates AS available_crates
        FROM required r
        JOIN size_owner_credit c ON c."ownerId" = r."ownerId"
       WHERE r.capacity IS NOT NULL
    ), expected_size_returns AS (
      SELECT "typeId", "ownerId", capacity, quantity,
             GREATEST(0, LEAST(required_crates, available_crates - prior_crates)) AS crates
        FROM size_targets
    ), expected_legacy_returns AS (
      SELECT r."typeId", r.quantity,
             LEAST(r.quantity, c."availableQuantity"::bigint) AS returned
        FROM required r
        JOIN purchase_empties_checks c
          ON c."purchaseId" = purchase_id AND c."typeId" = r."typeId"
       WHERE r.capacity IS NULL
    ), events AS (
      SELECT e."typeId",
             COALESCE(SUM(-e.quantity::bigint) FILTER (WHERE e."eventType" = 'RETURNED_FOR_PURCHASE'), 0)::bigint AS returned,
             COALESCE(SUM(e.quantity) FILTER (WHERE e."eventType" = 'SUPPLIED_FREE'), 0)::bigint AS gifted,
             COALESCE(SUM(e.quantity) FILTER (WHERE e."eventType" = 'PURCHASE_DEBT'), 0)::bigint AS owed
        FROM supplier_empties_events e
       WHERE e."purchaseId" = purchase_id AND e."reversesEntryId" IS NULL
         AND e."eventType" IN ('RETURNED_FOR_PURCHASE', 'SUPPLIED_FREE', 'PURCHASE_DEBT')
       GROUP BY e."typeId"
    ), size_returned_by_owner AS (
      SELECT t."ownerId", SUM((-e.quantity::bigint) / t.capacity::bigint) AS crates
        FROM supplier_empties_events e
        JOIN empties_types t ON t.id = e."typeId"
       WHERE e."purchaseId" = purchase_id AND e."reversesEntryId" IS NULL
         AND e."eventType" = 'RETURNED_FOR_PURCHASE' AND t.capacity IS NOT NULL
       GROUP BY t."ownerId"
    )
    SELECT 1 FROM expected_legacy_returns x
    LEFT JOIN events e ON e."typeId" = x."typeId"
    WHERE COALESCE(e.returned, 0) <> x.returned
       OR COALESCE(e.gifted, 0) + COALESCE(e.owed, 0) <> x.quantity - x.returned
  ) OR EXISTS (
    WITH required AS (
      SELECT r."typeId", SUM(r.quantity)::bigint AS quantity,
             t."ownerId", t.capacity
        FROM purchase_empties_requirements r
        JOIN purchase_lines l ON l.id = r."purchaseLineId"
        JOIN empties_types t ON t.id = r."typeId"
       WHERE l."purchaseId" = purchase_id
       GROUP BY r."typeId", t."ownerId", t.capacity
       HAVING SUM(r.quantity) > 0
    ), size_owner_credit AS (
      SELECT r."ownerId", MIN(c."availableQuantity"::bigint / r.capacity::bigint) AS crates
        FROM required r
        JOIN purchase_empties_checks c
          ON c."purchaseId" = purchase_id AND c."typeId" = r."typeId"
       WHERE r.capacity IS NOT NULL
       GROUP BY r."ownerId"
    ), size_targets AS (
      SELECT r."typeId", r."ownerId", r.capacity, r.quantity,
             r.quantity / r.capacity::bigint AS required_crates,
             COALESCE(SUM(r.quantity / r.capacity::bigint) OVER (
               PARTITION BY r."ownerId" ORDER BY r."typeId"
               ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
             ), 0) AS prior_crates,
             c.crates AS available_crates
        FROM required r
        JOIN size_owner_credit c ON c."ownerId" = r."ownerId"
       WHERE r.capacity IS NOT NULL
    ), expected_size_returns AS (
      SELECT "typeId", "ownerId", capacity, quantity,
             GREATEST(0, LEAST(required_crates, available_crates - prior_crates)) AS crates
        FROM size_targets
    ), events AS (
      SELECT e."typeId",
             COALESCE(SUM(e.quantity) FILTER (WHERE e."eventType" = 'SUPPLIED_FREE'), 0)::bigint AS gifted,
             COALESCE(SUM(e.quantity) FILTER (WHERE e."eventType" = 'PURCHASE_DEBT'), 0)::bigint AS owed
        FROM supplier_empties_events e
       WHERE e."purchaseId" = purchase_id AND e."reversesEntryId" IS NULL
         AND e."eventType" IN ('SUPPLIED_FREE', 'PURCHASE_DEBT')
       GROUP BY e."typeId"
    ), size_returned_by_owner AS (
      SELECT t."ownerId", SUM((-e.quantity::bigint) / t.capacity::bigint) AS crates
        FROM supplier_empties_events e
        JOIN empties_types t ON t.id = e."typeId"
       WHERE e."purchaseId" = purchase_id AND e."reversesEntryId" IS NULL
         AND e."eventType" = 'RETURNED_FOR_PURCHASE' AND t.capacity IS NOT NULL
       GROUP BY t."ownerId"
    )
    SELECT 1 FROM expected_size_returns x
    LEFT JOIN events e ON e."typeId" = x."typeId"
    WHERE COALESCE(e.gifted, 0) + COALESCE(e.owed, 0)
          <> x.quantity - x.crates * x.capacity::bigint
  ) OR EXISTS (
    WITH required AS (
      SELECT r."typeId", SUM(r.quantity)::bigint AS quantity,
             t."ownerId", t.capacity
        FROM purchase_empties_requirements r
        JOIN purchase_lines l ON l.id = r."purchaseLineId"
        JOIN empties_types t ON t.id = r."typeId"
       WHERE l."purchaseId" = purchase_id
       GROUP BY r."typeId", t."ownerId", t.capacity
       HAVING SUM(r.quantity) > 0 AND t.capacity IS NOT NULL
    ), expected AS (
      SELECT "ownerId", SUM(GREATEST(0, LEAST(quantity / capacity::bigint, available_crates - prior_crates))) AS crates
        FROM (
          SELECT r."typeId", r."ownerId", r.capacity, r.quantity,
                 COALESCE(SUM(r.quantity / r.capacity::bigint) OVER (
                   PARTITION BY r."ownerId" ORDER BY r."typeId"
                   ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING
                 ), 0) AS prior_crates,
                 c.crates AS available_crates
            FROM required r
            JOIN (
              SELECT r2."ownerId", MIN(c."availableQuantity"::bigint / r2.capacity::bigint) AS crates
                FROM required r2
                JOIN purchase_empties_checks c
                  ON c."purchaseId" = purchase_id AND c."typeId" = r2."typeId"
               GROUP BY r2."ownerId"
            ) c ON c."ownerId" = r."ownerId"
        ) allocated
       GROUP BY "ownerId"
    ), returned AS (
      SELECT t."ownerId", SUM((-e.quantity::bigint) / t.capacity::bigint) AS crates
        FROM supplier_empties_events e
        JOIN empties_types t ON t.id = e."typeId"
       WHERE e."purchaseId" = purchase_id AND e."reversesEntryId" IS NULL
         AND e."eventType" = 'RETURNED_FOR_PURCHASE' AND t.capacity IS NOT NULL
       GROUP BY t."ownerId"
    )
    SELECT 1 FROM expected x FULL JOIN returned r ON r."ownerId" = x."ownerId"
     WHERE (x."ownerId" IS NULL AND r.crates <> 0)
        OR (r."ownerId" IS NULL AND x.crates <> 0)
        OR COALESCE(x.crates, 0) <> COALESCE(r.crates, 0)
  ) OR EXISTS (
    SELECT 1 FROM supplier_empties_events e
    JOIN empties_types t ON t.id = e."typeId"
     WHERE e."purchaseId" = purchase_id AND e."reversesEntryId" IS NULL
       AND e."eventType" IN ('RETURNED_FOR_PURCHASE', 'SUPPLIED_FREE', 'PURCHASE_DEBT')
       AND NOT (
         (e."eventType" <> 'RETURNED_FOR_PURCHASE' AND EXISTS (
           SELECT 1 FROM purchase_empties_requirements r
           JOIN purchase_lines l ON l.id = r."purchaseLineId"
            WHERE l."purchaseId" = purchase_id AND r."typeId" = e."typeId" AND r.quantity > 0
         ))
         OR (e."eventType" = 'RETURNED_FOR_PURCHASE' AND (
           (t.capacity IS NULL AND EXISTS (
             SELECT 1 FROM purchase_empties_requirements r
             JOIN purchase_lines l ON l.id = r."purchaseLineId"
              WHERE l."purchaseId" = purchase_id AND r."typeId" = e."typeId" AND r.quantity > 0
           ))
           OR (t.capacity IS NOT NULL AND EXISTS (
             SELECT 1 FROM purchase_empties_requirements r
             JOIN purchase_lines l ON l.id = r."purchaseLineId"
             JOIN empties_types target ON target.id = r."typeId"
              WHERE l."purchaseId" = purchase_id AND r.quantity > 0
                AND target.capacity IS NOT NULL AND target."ownerId" = t."ownerId"
           ))
         ))
       )
  ) THEN RAISE EXCEPTION 'The purchase has an unresolved or incorrect empties shortage.'; END IF;
END;
$$;
