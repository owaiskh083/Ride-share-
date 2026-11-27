-- =====================================================================
-- RideShare - analytical query pack
-- 16 queries covering: filtering, aggregation, joins, CTEs, window
-- functions, subqueries, set operations and index-aware plans.
--
-- Run:  psql -d app -f sql/03_queries.sql
-- Every query starts with a comment stating the business question and
-- the SQL technique it demonstrates.
-- =====================================================================
SET search_path TO rideshare, public;

\echo ''
\echo 'Q1. KPI summary: how many trips, what completion rate, what revenue?'
\echo '    Technique: conditional aggregation (FILTER) in one pass.'
\echo ''
SELECT  COUNT(*)                                                        AS total_requests,
        COUNT(*) FILTER (WHERE trip_status = 'completed')               AS completed,
        COUNT(*) FILTER (WHERE trip_status = 'cancelled')               AS cancelled,
        ROUND(100.0 * COUNT(*) FILTER (WHERE trip_status = 'cancelled')
              / COUNT(*), 2)                                            AS cancellation_pct,
        ROUND(AVG(distance_km) FILTER (WHERE trip_status = 'completed'), 2) AS avg_km,
        ROUND((SELECT SUM(total_fare) FROM fares), 2)                   AS gross_revenue
FROM trips;

\echo ''
\echo 'Q2. Which pickup zones generate the most revenue per trip?'
\echo '    Technique: multi-table join + GROUP BY ... HAVING + ordering.'
\echo ''
SELECT  z.zone_name,
        z.zone_type,
        COUNT(t.trip_id)                          AS trips,
        ROUND(SUM(f.total_fare), 2)               AS revenue,
        ROUND(AVG(f.total_fare), 2)               AS avg_fare,
        ROUND(AVG(t.distance_km), 2)              AS avg_km,
        ROUND(AVG(t.surge_multiplier), 2)         AS avg_surge
FROM trips t
JOIN zones z ON z.zone_id = t.pickup_zone_id
JOIN fares f ON f.trip_id = t.trip_id
GROUP BY z.zone_id, z.zone_name, z.zone_type
HAVING COUNT(t.trip_id) >= 20
ORDER BY revenue DESC
LIMIT 10;

\echo ''
\echo 'Q3. When is demand highest? Trip requests by hour of day.'
\echo '    Technique: date-part extraction + aggregation + percentage share'
\echo '               with a window function.'
\echo ''
SELECT  EXTRACT(HOUR FROM requested_at)::INT                  AS hour_of_day,
        COUNT(*)                                              AS requests,
        COUNT(*) FILTER (WHERE trip_status = 'completed')     AS completed,
        ROUND(AVG(surge_multiplier), 2)                       AS avg_surge,
        ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 2)    AS pct_of_demand
FROM trips
GROUP BY 1
ORDER BY requests DESC
LIMIT 10;

\echo ''
\echo 'Q4. Driver league table: earnings, rating and rank.'
\echo '    Technique: window functions RANK() and NTILE() over a view.'
\echo ''
SELECT  driver_name,
        completed_trips,
        total_earnings,
        avg_rider_rating,
        cancellation_pct,
        RANK()       OVER (ORDER BY total_earnings DESC)          AS earnings_rank,
        NTILE(4)     OVER (ORDER BY total_earnings DESC)          AS earnings_quartile,
        ROUND((100.0 * PERCENT_RANK() OVER (ORDER BY total_earnings))::numeric, 1)
                                                                  AS percentile
FROM vw_driver_performance
WHERE total_trips > 0
ORDER BY earnings_rank
LIMIT 15;

\echo ''
\echo 'Q5. Top 3 earning drivers inside every pickup zone.'
\echo '    Technique: window function in a subquery (top-N per group).'
\echo ''
WITH driver_zone AS (
    SELECT  z.zone_name,
            d.full_name,
            ROUND(SUM(f.total_fare), 2) AS earnings,
            COUNT(*)                    AS trips,
            RANK() OVER (PARTITION BY z.zone_id ORDER BY SUM(f.total_fare) DESC) AS rnk
    FROM trips t
    JOIN zones   z ON z.zone_id = t.pickup_zone_id
    JOIN drivers d ON d.driver_id = t.driver_id
    JOIN fares   f ON f.trip_id = t.trip_id
    WHERE t.trip_status = 'completed'
    GROUP BY z.zone_id, z.zone_name, d.driver_id, d.full_name
)
SELECT zone_name, rnk, full_name, trips, earnings
FROM driver_zone
WHERE rnk <= 3
ORDER BY zone_name, rnk;

\echo ''
\echo 'Q6. Do big spenders differ from the average rider?'
\echo '    Technique: CTE + window AVG as a comparison baseline.'
\echo ''
WITH rider_totals AS (
    SELECT  r.rider_id,
            r.full_name,
            COUNT(t.trip_id)                                        AS trips,
            ROUND(COALESCE(SUM(f.total_fare), 0), 2)                AS spend
    FROM riders r
    LEFT JOIN trips t ON t.rider_id = r.rider_id AND t.trip_status = 'completed'
    LEFT JOIN fares f ON f.trip_id = t.trip_id
    GROUP BY r.rider_id, r.full_name
)
SELECT  full_name,
        trips,
        spend,
        ROUND(AVG(spend) OVER (), 2)                    AS avg_rider_spend,
        ROUND(spend - AVG(spend) OVER (), 2)            AS delta_vs_avg,
        CASE WHEN spend > 2 * AVG(spend) OVER () THEN 'high value'
             WHEN spend > AVG(spend) OVER ()     THEN 'above average'
             ELSE 'below average' END                   AS segment
FROM rider_totals
WHERE trips >= 5
ORDER BY spend DESC
LIMIT 15;

\echo ''
\echo 'Q7. Month over month revenue growth.'
\echo '    Technique: date_trunc + LAG() window function.'
\echo ''
WITH monthly AS (
    SELECT  DATE_TRUNC('month', t.requested_at)::DATE AS month,
            COUNT(*)                                  AS trips,
            ROUND(SUM(f.total_fare), 2)               AS revenue
    FROM trips t
    JOIN fares f ON f.trip_id = t.trip_id
    WHERE t.trip_status = 'completed'
    GROUP BY 1
)
SELECT  month,
        trips,
        revenue,
        LAG(revenue) OVER (ORDER BY month)                        AS prev_month,
        ROUND(100.0 * (revenue - LAG(revenue) OVER (ORDER BY month))
              / NULLIF(LAG(revenue) OVER (ORDER BY month), 0), 1) AS growth_pct
FROM monthly
ORDER BY month;

\echo ''
\echo 'Q8. Payment behaviour: method mix and settlement status.'
\echo '    Technique: two-way aggregation + window share.'
\echo ''
SELECT  payment_method,
        COUNT(*)                                             AS payments,
        ROUND(SUM(amount), 2)                                AS amount,
        ROUND(100.0 * COUNT(*) / SUM(COUNT(*)) OVER (), 1)   AS pct_of_payments,
        COUNT(*) FILTER (WHERE payment_status = 'paid')      AS paid,
        COUNT(*) FILTER (WHERE payment_status = 'pending')   AS pending,
        COUNT(*) FILTER (WHERE payment_status = 'failed')    AS failed
FROM payments
GROUP BY payment_method
ORDER BY amount DESC;

\echo ''
\echo 'Q9. Which routes are busiest, and what do they earn?'
\echo '    Technique: querying a pre-aggregated view.'
\echo ''
SELECT  pickup_zone, dropoff_zone, trip_count, avg_distance_km, avg_fare,
        ROUND(trip_count * avg_fare, 0) AS est_revenue
FROM vw_od_matrix
ORDER BY trip_count DESC
LIMIT 12;

\echo ''
\echo 'Q10. Does surge pricing hurt completion?'
\echo '     Technique: CASE bucketing + grouped comparison.'
\echo ''
SELECT  CASE WHEN surge_multiplier < 1.20 THEN '1.00-1.19'
             WHEN surge_multiplier < 1.50 THEN '1.20-1.49'
             WHEN surge_multiplier < 1.80 THEN '1.50-1.79'
             ELSE '1.80+' END                                        AS surge_band,
        COUNT(*)                                                     AS requests,
        COUNT(*) FILTER (WHERE trip_status = 'completed')            AS completed,
        ROUND(100.0 * COUNT(*) FILTER (WHERE trip_status = 'completed')
              / COUNT(*), 1)                                         AS completion_pct,
        ROUND(AVG(EXTRACT(EPOCH FROM (accepted_at - requested_at)) / 60.0), 2)
                                                                     AS avg_wait_min
FROM trips
WHERE accepted_at IS NOT NULL
GROUP BY 1
ORDER BY surge_band;

\echo ''
\echo 'Q11. Which drivers cancel more often than the fleet average?'
\echo '     Technique: HAVING with a scalar subquery as the benchmark.'
\echo ''
SELECT  driver_name,
        total_trips,
        cancelled_trips,
        cancellation_pct,
        (SELECT ROUND(100.0 * COUNT(*) FILTER (WHERE trip_status = 'cancelled')
                      / COUNT(*), 2) FROM trips) AS fleet_cancellation_pct
FROM vw_driver_performance
WHERE total_trips >= 8
GROUP BY driver_name, total_trips, cancelled_trips, cancellation_pct
HAVING cancellation_pct > (SELECT 100.0 * COUNT(*) FILTER (WHERE trip_status = 'cancelled')
                                  / COUNT(*) FROM trips)
ORDER BY cancellation_pct DESC
LIMIT 10;

\echo ''
\echo 'Q12. Rider retention: monthly active riders and repeat rate.'
\echo '     Technique: date_trunc + COUNT(DISTINCT) + window share.'
\echo ''
WITH monthly_riders AS (
    SELECT  DATE_TRUNC('month', requested_at)::DATE AS month,
            COUNT(DISTINCT rider_id)                AS active_riders,
            COUNT(*)                                AS trips
    FROM trips
    WHERE trip_status = 'completed'
    GROUP BY 1
)
SELECT  month,
        active_riders,
        trips,
        ROUND(trips::NUMERIC / active_riders, 2)  AS trips_per_rider,
        ROUND(100.0 * active_riders / MAX(active_riders) OVER (), 1)
                                                  AS pct_of_peak
FROM monthly_riders
ORDER BY month;

\echo ''
\echo 'Q13. Are poorly rated trips also the cheapest / shortest?'
\echo '     Technique: bucketed aggregation over joined rating data.'
\echo ''
SELECT  r.driver_rating,
        COUNT(*)                          AS trips,
        ROUND(AVG(f.total_fare), 2)       AS avg_fare,
        ROUND(AVG(t.distance_km), 2)      AS avg_km,
        ROUND(AVG(t.duration_min), 1)     AS avg_min,
        COUNT(r.rider_comment)            AS comments
FROM trip_ratings r
JOIN trips t ON t.trip_id = r.trip_id
JOIN fares f ON f.trip_id = t.trip_id
GROUP BY r.driver_rating
ORDER BY r.driver_rating;

\echo ''
\echo 'Q14. Which zones are served but never used as a drop-off point?'
\echo '     Technique: NOT EXISTS.'
\echo ''
SELECT  z.zone_id, z.zone_name, z.zone_type
FROM zones z
WHERE EXISTS     (SELECT 1 FROM trips t WHERE t.pickup_zone_id  = z.zone_id)
  AND NOT EXISTS (SELECT 1 FROM trips t WHERE t.dropoff_zone_id = z.zone_id);

\echo ''
\echo 'Q15. Who are the riders with no completed trip at all?'
\echo '     Technique: anti-join (LEFT JOIN ... IS NULL).'
\echo ''
SELECT  r.rider_id, r.full_name, r.signup_date,
        COUNT(t.trip_id) AS cancelled_requests
FROM riders r
LEFT JOIN trips t
       ON t.rider_id = r.rider_id AND t.trip_status = 'completed'
WHERE t.trip_id IS NULL
GROUP BY r.rider_id, r.full_name, r.signup_date
ORDER BY cancelled_requests DESC, r.rider_id
LIMIT 10;

\echo ''
\echo 'Q16. Weekday vs weekend demand by zone type.'
\echo '     Technique: set operation (UNION ALL) over two filtered aggregates.'
\echo ''
SELECT  'weekend' AS period, z.zone_type, COUNT(*) AS trips,
        ROUND(AVG(f.total_fare), 2) AS avg_fare
FROM trips t
JOIN zones z ON z.zone_id = t.pickup_zone_id
JOIN fares f ON f.trip_id = t.trip_id
WHERE EXTRACT(ISODOW FROM t.requested_at) IN (6, 7)
GROUP BY z.zone_type
UNION ALL
SELECT  'weekday', z.zone_type, COUNT(*), ROUND(AVG(f.total_fare), 2)
FROM trips t
JOIN zones z ON z.zone_id = t.pickup_zone_id
JOIN fares f ON f.trip_id = t.trip_id
WHERE EXTRACT(ISODOW FROM t.requested_at) NOT IN (6, 7)
GROUP BY z.zone_type
ORDER BY period DESC, trips DESC;

\echo ''
\echo 'Q17. Index check: how does the planner answer "peak-hour trips"?'
\echo '     Technique: EXPLAIN (ANALYZE, BUFFERS) on the indexed timestamp.'
\echo ''
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT COUNT(*)
FROM trips
WHERE requested_at >= TIMESTAMP '2025-10-06 18:00:00'
  AND requested_at <  TIMESTAMP '2025-10-06 21:00:00';
