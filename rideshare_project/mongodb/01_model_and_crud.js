// =====================================================================
// RideShare - MongoDB model definition and CRUD walkthrough
// Run after mongodb/etl_trips_to_mongo.py:
//   mongosh --quiet mongodb://127.0.0.1:27017 mongodb/01_model_and_crud.js
// =====================================================================

const db = db.getSiblingDB("rideshare_mongo");
const col = db.getCollection("trip_telemetry");

print("\n=== 0. Collection statistics ===");
printjson(col.aggregate([
  { $group: {
      _id: null,
      documents: { $sum: 1 },
      gps_pings: { $sum: { $size: "$samples" } },
      avg_distance_km: { $avg: "$distance_km" },
      earliest: { $min: "$started_at" },
      latest: { $max: "$started_at" }
  }},
  { $project: { _id: 0, documents: 1, gps_pings: 1,
                avg_distance_km: { $round: ["$avg_distance_km", 2] },
                earliest: 1, latest: 1 } }
]).toArray());

// ---------------------------------------------------------------------
// JSON Schema validation: the point of a document store is that it can
// still say no. A trip must carry ids, a route LineString and pings.
// ---------------------------------------------------------------------
db.runCommand({
  collMod: "trip_telemetry",
  validator: {
    $jsonSchema: {
      bsonType: "object",
      required: ["trip_id", "driver_id", "pickup", "dropoff", "started_at", "route", "samples"],
      properties: {
        trip_id: { bsonType: "long", description: "must be the SQL trip id (long)" },
        driver_id: { bsonType: ["int", "long"] },
        distance_km: { bsonType: ["double", "int"], minimum: 0 },
        route: {
          bsonType: "object",
          required: ["type", "coordinates"],
          properties: {
            type: { enum: ["LineString"] },
            coordinates: { bsonType: "array", minItems: 2 }
          }
        },
        samples: {
          bsonType: "array", minItems: 2,
          items: {
            bsonType: "object",
            required: ["ts", "loc", "speed_kmph"],
            properties: { speed_kmph: { bsonType: ["double", "int"], minimum: 0 } }
          }
        }
      }
    }
  },
  validationLevel: "moderate",
  validationAction: "warn"      // warn in class; use "error" in production
});
print("\n=== 1. Schema validator attached to trip_telemetry ===");
printjson(db.getCollectionInfos({ name: "trip_telemetry" })[0].options);

// ---------------------------------------------------------------------
// CREATE
// ---------------------------------------------------------------------
print("\n=== 2. CREATE: insert one synthetic trip document ===");
const demo = {
  trip_id: Long("900001"),
  rider_id: 12,
  driver_id: 7,
  vehicle_category: "sedan",
  city: "Bengaluru",
  pickup: { zone: "MG Road", zone_type: "business",
            loc: { type: "Point", coordinates: [77.6068, 12.9756] } },
  dropoff: { zone: "Koramangala", loc: { type: "Point", coordinates: [77.6245, 12.9352] } },
  started_at: new Date("2025-11-24T09:10:00Z"),
  ended_at: new Date("2025-11-24T09:38:00Z"),
  distance_km: 6.4,
  duration_min: 28.0,
  surge_multiplier: 1.2,
  avg_speed_kmph: 13.7,
  route: { type: "LineString", coordinates: [[77.6068, 12.9756], [77.6150, 12.9550], [77.6245, 12.9352]] },
  samples: [],
  device: { make: "Samsung", model: "Galaxy A54", os: "Android 14" },
  app_version: "9.0.0"
};
// two real pings keep the document valid against the validator above
demo.samples = [
  { seq: 0, ts: new Date("2025-11-24T09:10:00Z"), loc: { type: "Point", coordinates: [77.6068, 12.9756] }, speed_kmph: 12.0 },
  { seq: 1, ts: new Date("2025-11-24T09:38:00Z"), loc: { type: "Point", coordinates: [77.6245, 12.9352] }, speed_kmph: 18.5 }
];

const ins = col.insertOne(demo);
print("inserted _id:", ins.insertedId);

// ---------------------------------------------------------------------
// READ
// ---------------------------------------------------------------------
print("\n=== 3. READ: fetch it back with a projection ===");
printjson(col.findOne(
  { trip_id: Long("900001") },
  { _id: 0, trip_id: 1, "pickup.zone": 1, "dropoff.zone": 1, distance_km: 1, "samples.speed_kmph": 1 }
));

print("\n=== 4. READ: driver 7's last two trips (compound index scan) ===");
printjson(col.find({ driver_id: { $in: [7] } },
                   { _id: 0, trip_id: 1, started_at: 1, distance_km: 1 })
              .sort({ started_at: -1 }).limit(2).toArray());

// ---------------------------------------------------------------------
// UPDATE
// ---------------------------------------------------------------------
print("\n=== 5. UPDATE: append a GPS ping and correct the distance ===");
const upd = col.updateOne(
  { trip_id: Long("900001") },
  {
    $push: { samples: { seq: 2, ts: new Date("2025-11-24T09:20:00Z"),
                        loc: { type: "Point", coordinates: [77.6180, 12.9480] },
                        speed_kmph: 9.5 } },
    $set: { distance_km: 6.7, avg_speed_kmph: 14.4 }
  }
);
printjson(upd);
print("samples now:", col.findOne({ trip_id: Long("900001") }, { _id: 0, samples: 1 }).samples.length);

// ---------------------------------------------------------------------
// DELETE
// ---------------------------------------------------------------------
print("\n=== 6. DELETE: remove the demo document ===");
printjson(col.deleteOne({ trip_id: Long("900001") }));
print("remaining documents:", col.countDocuments({}));

print("\n=== 7. Index inventory ===");
col.getIndexes().forEach(i => print(`  ${i.name.padEnd(22)} ${JSON.stringify(i.key)}`));
