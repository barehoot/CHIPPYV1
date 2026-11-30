-- Snowflake ML share forecast: SNOWFLAKE.ML.FORECAST (gradient-boosted, seasonality-aware) on weekly value share for
-- every brand x market in the scope category, trained on all weeks to the run's as-of week (back to 2020). Replaces the
-- mechanical "if the latest week persists" projection as the forecast the agents and Shift Detail use.
--   ML.FC_SHARE_WEEKLY       the model (multi-series: one series per MARKET_ID x BRAND)
--   APP.SHARE_FORECAST       per run: the next FC_HORIZON_WEEKS weeks, forecast with FC_INTERVAL bounds (share, 0-1)
--   APP.SHARE_FORECAST_EVAL  per run: holdout accuracy per series (MAPE, MAE) from SHOW_EVALUATION_METRICS
-- Non-critical, cost-capped step (run_week step 11, "FORECAST"). Numbers are model output: label them as forecasts.
USE ROLE SR_DEV;

CREATE TABLE IF NOT EXISTS SR_DB.APP.SHARE_FORECAST (
  RUN_ID        VARCHAR(36) NOT NULL,
  MARKET_ID     VARCHAR     NOT NULL,
  CATEGORY      VARCHAR     NOT NULL,
  BRAND         VARCHAR     NOT NULL,
  WEEK_END_DATE DATE        NOT NULL,
  FORECAST      FLOAT,      -- value share, fraction
  LOWER_BOUND   FLOAT,
  UPPER_BOUND   FLOAT,
  CREATED_AT    TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE TABLE IF NOT EXISTS SR_DB.APP.SHARE_FORECAST_EVAL (
  RUN_ID     VARCHAR(36) NOT NULL,
  MARKET_ID  VARCHAR     NOT NULL,
  BRAND      VARCHAR     NOT NULL,
  MAPE       FLOAT,      -- mean absolute percentage error on the holdout, fraction
  MAE        FLOAT,      -- mean absolute error on the holdout, share fraction
  CREATED_AT TIMESTAMP_LTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE PROCEDURE SR_DB.APP.SP_ML_SHARE_FORECAST(P_RUN_ID VARCHAR)
RETURNS NUMBER
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
  as_of    DATE;
  cat      VARCHAR;
  horizon  NUMBER;
  interval FLOAT;
  holdout  NUMBER;
  n        NUMBER DEFAULT 0;
BEGIN
  EXECUTE IMMEDIATE 'ALTER SESSION SET QUERY_TAG = ''SR|run=' || P_RUN_ID || '|step=FORECAST''';
  SELECT AS_OF_WEEK INTO :as_of FROM SR_DB.OPS.RUN_LOG WHERE RUN_ID = :P_RUN_ID;
  cat      := SR_DB.OPS.CFG('SCOPE_CATEGORY')::VARCHAR;
  horizon  := SR_DB.OPS.CFG('FC_HORIZON_WEEKS')::NUMBER;
  interval := SR_DB.OPS.CFG('FC_INTERVAL')::FLOAT;
  holdout  := SR_DB.OPS.CFG('FC_HOLDOUT_WEEKS')::NUMBER;
  DELETE FROM SR_DB.APP.SHARE_FORECAST WHERE RUN_ID = :P_RUN_ID;
  DELETE FROM SR_DB.APP.SHARE_FORECAST_EVAL WHERE RUN_ID = :P_RUN_ID;

  -- training series: weekly value share per market x brand, every week up to the run's as-of week
  CREATE OR REPLACE TEMPORARY TABLE SR_DB.ML.TMP_FC_TRAIN AS
  SELECT ARRAY_CONSTRUCT(MARKET_ID, BRAND)::VARIANT AS SERIES, WEEK_END_DATE::TIMESTAMP_NTZ AS TS,
         VALUE_SHARE::FLOAT AS Y
  FROM SR_DB.CORE.DT_SHARE_WEEK
  WHERE CATEGORY = :cat AND WEEK_END_DATE <= :as_of AND VALUE_SHARE IS NOT NULL;

  -- TABLE(<temp table>) resolves at create time, so the ML statements run through EXECUTE IMMEDIATE (L7 note)
  EXECUTE IMMEDIATE '
  CREATE OR REPLACE SNOWFLAKE.ML.FORECAST SR_DB.ML.FC_SHARE_WEEKLY(
    INPUT_DATA => TABLE(SR_DB.ML.TMP_FC_TRAIN), SERIES_COLNAME => ''SERIES'', TIMESTAMP_COLNAME => ''TS'',
    TARGET_COLNAME => ''Y'',
    CONFIG_OBJECT => {''on_error'': ''skip'', ''evaluate'': TRUE,
                      ''evaluation_config'': {''n_splits'': 1, ''test_size'': ' || holdout || ',
                                              ''prediction_interval'': ' || interval || '}})';

  EXECUTE IMMEDIATE '
  CREATE OR REPLACE TEMPORARY TABLE SR_DB.ML.TMP_FC_OUT AS
  SELECT SERIES, TS, FORECAST, LOWER_BOUND, UPPER_BOUND
  FROM TABLE(SR_DB.ML.FC_SHARE_WEEKLY!FORECAST(FORECASTING_PERIODS => ' || horizon || ',
                                                CONFIG_OBJECT => {''prediction_interval'': ' || interval || '}))';
  -- shares stay within 0 and 1
  INSERT INTO SR_DB.APP.SHARE_FORECAST (RUN_ID, MARKET_ID, CATEGORY, BRAND, WEEK_END_DATE, FORECAST, LOWER_BOUND, UPPER_BOUND)
  SELECT :P_RUN_ID, SERIES[0]::VARCHAR, :cat, SERIES[1]::VARCHAR, TS::DATE,
         LEAST(GREATEST(FORECAST, 0), 1), LEAST(GREATEST(LOWER_BOUND, 0), 1), LEAST(GREATEST(UPPER_BOUND, 0), 1)
  FROM SR_DB.ML.TMP_FC_OUT;
  n := SQLROWCOUNT;

  EXECUTE IMMEDIATE '
  CREATE OR REPLACE TEMPORARY TABLE SR_DB.ML.TMP_FC_EVAL AS
  SELECT SERIES, ERROR_METRIC, METRIC_VALUE FROM TABLE(SR_DB.ML.FC_SHARE_WEEKLY!SHOW_EVALUATION_METRICS())';
  -- holdout accuracy per series
  INSERT INTO SR_DB.APP.SHARE_FORECAST_EVAL (RUN_ID, MARKET_ID, BRAND, MAPE, MAE)
  SELECT :P_RUN_ID, SERIES[0]::VARCHAR, SERIES[1]::VARCHAR,
         MAX(IFF(ERROR_METRIC = 'MAPE', METRIC_VALUE, NULL)), MAX(IFF(ERROR_METRIC = 'MAE', METRIC_VALUE, NULL))
  FROM SR_DB.ML.TMP_FC_EVAL
  GROUP BY SERIES;
  RETURN n;
END;
$$;
