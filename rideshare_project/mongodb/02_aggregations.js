// =====================================================================
// RideShare - MongoDB aggregation pipelines over GPS trip telemetry
//   mongosh --quiet mongodb://127.0.0.1:27017 mongodb/02_aggregations.js
// =====================================================================

const db = db.getSiblingDB("rideshare_mongo");
const col = db.getCollection("trip_telemetry");

// ---------------------------------------------------------------------
print("\n=== A1. Demand by pickup zone and time band ===");
// Business question: where and when do we need idle cars?
// Technique: $switch bucketing on the hour, $group, $sort, $project.
printjson(col.aggregate([
  { $project: {
      zone: "$pickup.zone",
      band: { $switch: {
          branches: [
            { case: { $lt: [{ $hour: { date: "$started_at", timezone: "+05:30" } }, 6] }, then: "00-05 night" },
            { case: { $lt: [{ $hour: { date: "$started_at", timezone: "+05:30" } }, 11] }, then: "06-10 morning peak" },
            { case: { $lt: [{ $hour: { date: "$started_at", timezone: "+05:30" } }, 16] }, then: "11-15 midday" },
            { case: { $lt: [{ $hour: { date: "$started_at", timezone: "+05:30" } }, 22] }, then: "16-21 evening peak" }
          ],
          default: "22-23 late night"
      }},
      distance_km: 1, surge: "$surge_multiplier"
  }},
  { $group: {
      _id: { zone: "$zone", band: "$band" },
      trips: { $sum: 1 },
      avg_km: { $avg: "$distance_km" },
      avg_surge: { $avg: "$surge" }
  }},
  { $sort: { trips: -1 } },
  { $limit: 10 },
  { $project: { _id: 0, zone: "$_id.zone", band: "$_id.band", trips: 1,
                avg_km: { $round: ["$avg_km", 2] },
                avg_surge: { $round: ["$avg_surge", 2] } } }
]).toArray());

// ---------------------------------------------------------------------
print("\n=== A2. Driver distance leaderboard (telemetry side) ===");
// Business question: who really drives the most, and how fast?
// Technique: $group with $sum/$avg/$dateToString, then $lookup-free sort.
printjson(col.aggregate([
  { $group: {
      _id: "$driver_id",
      trips: { $sum: 1 },
      total_km: { $sum: "$distance_km" },
      total_min: { $sum: "$duration_min" },
      avg_speed: { $avg: "$avg_speed_kmph" },
      pings: { $sum: { $size: "$samples" } }
  }},
  { $match: { trips: { $gte: 5 } } },
  { $sort: { total_km: -1 } },
  { $limit: 10 },
  { $project: { _id: 0, driver_id: "$_id", trips: 1,
                total_km: { $round: ["$total_km", 1] },
                hours: { $round: [{ $divide: ["$total_min", 60] }, 1] },
                avg_speed: { $round: ["$avg_speed", 1] },
                gps_pings: "$pings" } }
]).toArray());

// ---------------------------------------------------------------------
print("\n=== A3. Speed profile: how many trips contain a harsh event? ===");
// Business question: safety scoring needs the worst ping, not the average.
// Technique: $filter + $size + $max inside a document, $bucket by speed.
printjson(col.aggregate([
  { $project: {
      driver_id: 1,
      max_speed: { $max: "$samples.speed_kmph" },
      speeding_pings: { $size: { $filter: {
          input: "$samples",
          as: "s",
          cond: { $gt: ["$$s.speed_kmph", 60] }
      }}}
  }},
  { $project: {
      driver_id: 1,
      max_speed: { $round: ["$max_speed", 1] },
      speeding_pings: 1,
      category: { $switch: {
          branches: [
            { case: { $gt: ["$max_speed", 80] }, then: "harsh (80+)" },
            { case: { $gt: ["$max_speed", 60] }, then: "fast (60-80)" }
          ],
          default: "normal (<60)"
      }}
  }},
  { $group: {
      _id: "$category",
      trips: { $sum: 1 },
      speeding_pings: { $sum: "$speeding_pings" },
      worst_speed: { $max: "$max_speed" }
  }},
  { $sort: { trips: -1 } },
  { $project: { _id: 0, category: "$_id", trips: 1, speeding_pings: 1, worst_speed: 1 } }
]).toArray());

// ---------------------------------------------------------------------
print("\n=== A4. Busiest origin-destination pairs (route analytics) ===");
// Technique: $group on two nested fields, $lookup into zones is not needed
// because the zone name is embedded - that is the point of the model.
printjson(col.aggregate([
  { $group: {
      _id: { from: "$pickup.zone", to: "$dropoff.zone" },
      trips: { $sum: 1 },
      avg_km: { $avg: "$distance_km" },
      avg_surge: { $avg: "$surge_multiplier" }
  }},
  { $match: { trips: { $gte: 4 } } },
  { $sort: { trips: -1 } },
  { $limit: 10 },
  { $project: { _id: 0, route: { $concat: ["$_id.from", " -> ", "$_id.to"] },
                trips: 1,
                avg_km: { $round: ["$avg_km", 1] },
                avg_surge: { $round: ["$avg_surge", 2] } } }
]).toArray());

// ---------------------------------------------------------------------
print("\n=== A5. Daily telemetry volume and app-version split ===");
// Business question: is the fleet reporting steadily, which app builds
// still send data? Technique: $dateToString, $facet for two views.
printjson(col.aggregate([
  { $facet: {
      by_day: [
        { $group: {
            _id: { $dateToString: { format: "%Y-%m-%d", date: "$started_at", timezone: "+05:30" } },
            trips: { $sum: 1 },
            pings: { $sum: { $size: "$samples" } }
        }},
        { $sort: { _id: -1 } },
        { $limit: 7 },
        { $project: { _id: 0, day: "$_id", trips: 1, pings: 1 } }
      ],
      by_app: [
        { $group: { _id: "$app_version", trips: { $sum: 1 },
                    avg_speed: { $avg: "$avg_speed_kmph" } } },
        { $sort: { trips: -1 } },
        { $project: { _id: 0, app_version: "$_id", trips: 1,
                      avg_speed: { $round: ["$avg_speed", 1] } } }
      ]
  }}
]).toArray());

// ---------------------------------------------------------------------
print("\n=== A6. Surge vs actual pace: does a surge trip move slower? ===");
// Technique: $bucket on surge_multiplier with $avg accumulators.
printjson(col.aggregate([
  { $bucket: {
      groupBy: "$surge_multiplier",
      boundaries: [1.0, 1.2, 1.5, 1.8, 2.1],
      default: "other",
      output: {
        trips: { $sum: 1 },
        avg_km: { $avg: "$distance_km" },
        avg_speed: { $avg: "$avg_speed_kmph" },
        avg_pings: { $avg: { $size: "$samples" } }
      }
  }},
  { $project: { _id: 0, surge_band: "$_id", trips: 1,
                avg_km: { $round: ["$avg_km", 1] },
                avg_speed: { $round: ["$avg_speed", 1] },
                avg_pings: { $round: ["$avg_pings", 1] } } }
]).toArray());
