-- The fork's App tables (0090_app_callback_notifications) attach the universal
-- community write fence, which 9090_retire_community_write_fence drops with
-- `DROP FUNCTION enforce_community_write_fence()`. That statement fails while
-- any trigger still uses the function, and its list of dropped triggers does
-- not name these two tables. Drop them first. App writers are fenced in the
-- application by community admission, as docs/database.md requires.
SET LOCAL lock_timeout = '5s';

DROP TRIGGER IF EXISTS community_write_fence_apps ON apps;
DROP TRIGGER IF EXISTS community_write_fence_app_callback_deliveries ON app_callback_deliveries;
