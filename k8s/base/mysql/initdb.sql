-- Weather database for the weather / weather-java services.
-- Runs once, on first start of an empty MySQL data dir (docker-entrypoint-initdb.d).
-- Used by both docker compose (bind mount) and k8s (configMapGenerator).

CREATE DATABASE IF NOT EXISTS weather;
USE weather;

CREATE TABLE stations (
  id            INT          NOT NULL AUTO_INCREMENT PRIMARY KEY,
  code          CHAR(4)      NOT NULL UNIQUE,
  city          VARCHAR(64)  NOT NULL,
  country       CHAR(2)      NOT NULL,
  latitude      DECIMAL(7,4) NOT NULL,
  longitude     DECIMAL(7,4) NOT NULL,
  base_temp_c   DECIMAL(4,1) NOT NULL,
  temp_swing_c  DECIMAL(4,1) NOT NULL
);

CREATE TABLE observations (
  id             BIGINT       NOT NULL AUTO_INCREMENT PRIMARY KEY,
  station_id     INT          NOT NULL,
  observed_at    DATETIME     NOT NULL,
  temperature_c  DECIMAL(4,1) NOT NULL,
  humidity_pct   TINYINT      NOT NULL,
  wind_kph       DECIMAL(4,1) NOT NULL,
  pressure_hpa   DECIMAL(5,1) NOT NULL,
  -- Derived from temperature. Deliberately unindexed: the "anomaly" query scans on it.
  summary        VARCHAR(16)  AS (
    CASE
      WHEN temperature_c < -5 THEN 'Freezing'
      WHEN temperature_c <  0 THEN 'Bracing'
      WHEN temperature_c <  7 THEN 'Chilly'
      WHEN temperature_c < 13 THEN 'Cool'
      WHEN temperature_c < 18 THEN 'Mild'
      WHEN temperature_c < 24 THEN 'Warm'
      WHEN temperature_c < 28 THEN 'Balmy'
      WHEN temperature_c < 33 THEN 'Hot'
      WHEN temperature_c < 38 THEN 'Sweltering'
      ELSE 'Scorching'
    END) STORED,
  INDEX idx_obs_station_time (station_id, observed_at),
  CONSTRAINT fk_obs_station FOREIGN KEY (station_id) REFERENCES stations (id)
);

-- One row per /weatherforecast request, written by whichever service served it.
CREATE TABLE forecast_requests (
  id             BIGINT       NOT NULL AUTO_INCREMENT PRIMARY KEY,
  requested_at   DATETIME(3)  NOT NULL DEFAULT CURRENT_TIMESTAMP(3),
  service        VARCHAR(32)  NOT NULL,
  shard          VARCHAR(32)  NOT NULL,
  station_id     INT          NOT NULL,
  temperature_c  DECIMAL(4,1) NOT NULL,
  summary        VARCHAR(16)  NOT NULL,
  INDEX idx_req_time (requested_at)
);

INSERT INTO stations (code, city, country, latitude, longitude, base_temp_c, temp_swing_c) VALUES
  ('KSEA', 'Seattle',       'US',  47.4502, -122.3088, 12.0, 5.0),
  ('KSFO', 'San Francisco', 'US',  37.6213, -122.3790, 15.0, 4.0),
  ('KPHX', 'Phoenix',       'US',  33.4342, -112.0116, 31.0, 8.0),
  ('KDEN', 'Denver',        'US',  39.8561, -104.6737, 10.0, 9.0),
  ('KORD', 'Chicago',       'US',  41.9742,  -87.9073,  9.0, 6.0),
  ('KMIA', 'Miami',         'US',  25.7959,  -80.2870, 27.0, 3.0),
  ('KJFK', 'New York',      'US',  40.6413,  -73.7781, 13.0, 5.0),
  ('KATL', 'Atlanta',       'US',  33.6407,  -84.4277, 18.0, 6.0),
  ('PANC', 'Anchorage',     'US',  61.1743, -149.9963, -4.0, 4.0),
  ('CYYZ', 'Toronto',       'CA',  43.6777,  -79.6248,  7.0, 6.0),
  ('MMMX', 'Mexico City',   'MX',  19.4361,  -99.0719, 17.0, 7.0),
  ('EGLL', 'London',        'GB',  51.4700,   -0.4543, 11.0, 4.0),
  ('LFPG', 'Paris',         'FR',  49.0097,    2.5479, 12.0, 5.0),
  ('EDDB', 'Berlin',        'DE',  52.3667,   13.5033,  9.0, 5.0),
  ('OMDB', 'Dubai',         'AE',  25.2532,   55.3657, 34.0, 6.0),
  ('VIDP', 'Delhi',         'IN',  28.5562,   77.1000, 30.0, 7.0),
  ('RJTT', 'Tokyo',         'JP',  35.5494,  139.7798, 16.0, 4.0),
  ('WSSS', 'Singapore',     'SG',   1.3644,  103.9915, 28.0, 3.0),
  ('YSSY', 'Sydney',        'AU', -33.9399,  151.1753, 19.0, 5.0),
  ('SBGR', 'Sao Paulo',     'BR', -23.4356,  -46.4731, 21.0, 5.0);

-- Hourly observations for every station, for the `hours` hours ending at `until_hour`.
-- Daily cycle peaks mid-afternoon, plus a slow weekly drift and some noise.
CREATE PROCEDURE generate_observations(IN until_hour DATETIME, IN hours INT)
INSERT INTO observations (station_id, observed_at, temperature_c, humidity_pct, wind_kph, pressure_hpa)
WITH RECURSIVE hrs (h) AS (
  SELECT 0 UNION ALL SELECT h + 1 FROM hrs WHERE h < hours - 1
),
ts AS (
  SELECT s.id AS station_id, s.base_temp_c, s.temp_swing_c,
         TIMESTAMPADD(HOUR, -hrs.h, until_hour) AS observed_at
  FROM stations s CROSS JOIN hrs
),
t AS (
  SELECT station_id, observed_at,
         ROUND(base_temp_c
               + temp_swing_c * SIN(2 * PI() * (HOUR(observed_at) - 9) / 24)
               + 3 * SIN(2 * PI() * TO_DAYS(observed_at) / 7 + station_id)
               + RAND() * 4 - 2, 1) AS temperature_c
  FROM ts
)
SELECT station_id, observed_at, temperature_c,
       FLOOR(30 + RAND() * 65),
       ROUND(RAND() * 45, 1),
       ROUND(995 + RAND() * 35, 1)
FROM t;

-- Seed 30 days (~14k rows), then keep "latest" fresh with a new reading every hour.
CALL generate_observations(DATE_FORMAT(UTC_TIMESTAMP(), '%Y-%m-%d %H:00:00'), 24 * 30);
-- Refresh index stats now: the init server shuts down before InnoDB's background
-- recalculation runs, which would leave the table looking empty to the optimizer.
ANALYZE TABLE observations;

CREATE EVENT hourly_observations
  ON SCHEDULE EVERY 1 HOUR STARTS DATE_FORMAT(UTC_TIMESTAMP(), '%Y-%m-%d %H:00:00') + INTERVAL 1 HOUR
  DO CALL generate_observations(DATE_FORMAT(UTC_TIMESTAMP(), '%Y-%m-%d %H:00:00'), 1);

-- App user (both weather services). Demo credentials only.
CREATE USER IF NOT EXISTS 'doodle'@'%' IDENTIFIED BY 'doodle';
GRANT SELECT, INSERT, UPDATE, DELETE ON weather.* TO 'doodle'@'%';

-- Monitoring user for New Relic (nri-mysql / OTel mysql receiver), incl. query performance.
CREATE USER IF NOT EXISTS 'newrelic'@'%' IDENTIFIED BY 'newrelic';
GRANT SELECT, PROCESS, REPLICATION CLIENT ON *.* TO 'newrelic'@'%';
GRANT SELECT ON performance_schema.* TO 'newrelic'@'%';

FLUSH PRIVILEGES;
