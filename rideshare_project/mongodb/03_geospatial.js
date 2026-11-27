// =====================================================================
// RideShare - geospatial queries (why the GPS lives in MongoDB)
//   mongosh --quiet mongodb://127.0.0.1:27017 mongodb/03_geospatial.js
// =====================================================================

const db = db.getSiblingDB("rideshare_mongo");
const col = db.getCollection("trip_telemetry");

print("\n=== G1. $geoNear: trips that started within 1.5 km of MG Road ===");
// Uses the 2dsphere index on pickup.loc (key is explicit because the
// collection also has 2dsphere indexes on route and samples.loc).
// $geoNear must be the FIRST stage and returns the computed distance.
printjson(col.aggregate([
  { $geoNear: {
      near: { type: "Point", coordinates: [77.6068, 12.9756] },   // MG Road
      key: "pickup.loc",                   // several 2dsphere indexes exist
      distanceField: "distance_from_mg_road_m",
      maxDistance: 1500,
      spherical: true,
      query: { distance_km: { $gte: 5 } }
  }},
  { $limit: 5 },
  { $project: { _id: 0, trip_id: 1, "pickup.zone": 1, "dropoff.zone": 1,
                distance_km: 1,
                distance_from_mg_road_m: { $round: ["$distance_from_mg_road_m", 0] } } }
]).toArray());

print("\n=== G2. $geoWithin: how many GPS pings fall inside a 1 km box? ===");
// A point-in-polygon count over every embedded ping, answered by the
// multikey 2dsphere index on samples.loc.
const box = {
  type: "Polygon",
  coordinates: [[
    [77.600, 12.970], [77.615, 12.970], [77.615, 12.982],
    [77.600, 12.982], [77.600, 12.970]
  ]]
};
printjson(col.aggregate([
  { $unwind: "$samples" },
  { $match: { "samples.loc": { $geoWithin: { $geometry: box } } } },
  { $group: {
      _id: "$pickup.zone",
      pings: { $sum: 1 },
      avg_speed: { $avg: "$samples.speed_kmph" }
  }},
  { $sort: { pings: -1 } },
  { $limit: 6 },
  { $project: { _id: 0, pickup_zone: "$_id", pings: 1,
                avg_speed: { $round: ["$avg_speed", 1] } } }
]).toArray());

print("\n=== G3. Data quality: GPS-derived pace vs billed pace ===");
// Sanity check on telemetry: if the average of the in-trip pings differs
// from distance/duration by more than 40%, the route or the pings are wrong.
// Technique: $project with arithmetic, $expr comparison and $cond flagging.
printjson(col.aggregate([
  { $project: {
      trip_id: 1,
      billed_speed: { $round: [{ $divide: ["$distance_km", { $divide: ["$duration_min", 60] }] }, 1] },
      gps_speed: { $round: [{ $avg: "$samples.speed_kmph" }, 1] },
      pings: { $size: "$samples" }
  }},
  { $project: {
      trip_id: 1, billed_speed: 1, gps_speed: 1, pings: 1,
      flag: { $cond: [
          { $gt: [{ $abs: { $subtract: ["$gps_speed", "$billed_speed"] } },
                  { $multiply: ["$billed_speed", 0.4] }] },
          "mismatch", "ok"
      ]}
  }},
  { $group: { _id: "$flag", trips: { $sum: 1 }, avg_pings: { $avg: "$pings" } } },
  { $project: { _id: 0, flag: "$_id", trips: 1, avg_pings: { $round: ["$avg_pings", 1] } } }
]).toArray());

print("\n=== G4. Trips whose route passes within 300 m of MG Road ===");
// $near is only valid inside find(), not inside an aggregation $match.
printjson(col.find(
  { route: { $near: {
      $geometry: { type: "Point", coordinates: [77.6068, 12.9756] },
      $maxDistance: 300
  }}},
  { _id: 0, trip_id: 1, "pickup.zone": 1, "dropoff.zone": 1, distance_km: 1 }
).limit(5).toArray());
