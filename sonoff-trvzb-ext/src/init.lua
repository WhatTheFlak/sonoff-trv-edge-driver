-- SONOFF TRVZB / TRV-ZBT radiator valves regulated by an external Zigbee temperature sensor.
-- The driver forwards the sensor reading to the valve locally on the hub (no routines,
-- no cloud), using the valve's "external temperature" input in the SONOFF 0xFC11 cluster.

local capabilities = require "st.capabilities"
local ZigbeeDriver = require "st.zigbee"
local clusters = require "st.zigbee.zcl.clusters"
local cluster_base = require "st.zigbee.cluster_base"
local data_types = require "st.zigbee.data_types"
local device_management = require "st.zigbee.device_management"
local log = require "log"

local Thermostat = clusters.Thermostat
local TemperatureMeasurement = clusters.TemperatureMeasurement
local RelativeHumidity = clusters.RelativeHumidity
local PowerConfiguration = clusters.PowerConfiguration

-- SONOFF manufacturer cluster ("customSonoffTrvzb" / "customSonoffTrvzbt" in Zigbee2MQTT,
-- zigbee-herdsman-converters src/devices/sonoff.ts). Defined WITHOUT a manufacturer code.
local SONOFF_CLUSTER = 0xFC11
local ATTR_EXT_TEMP = 0x600D      -- int16, 0.01 °C, range 0..99.9 °C
local ATTR_SENSOR_SELECT = 0x600E -- uint8, write: 0 = internal, 1 = external
local SENSOR_SELECT_NAMES = {
  [0] = "internal",
  [1] = "external",
  [2] = "external offline (valve uses its internal sensor)",
  [3] = "external (resumed)",
}
-- If the valve rejects writes (UNSUPPORTED_ATTRIBUTE in the logs), try the manufacturer
-- code 0x1286 here. nil = write without a manufacturer code.
local MFG_CODE = nil

-- Valve regulation settings in 0xFC11
local ATTR_VALVE_OPEN = 0x600B -- uint8 %, opening while heating (both models)
local ATTR_VALVE_IDLE = 0x600C -- uint8 %, TRV-ZBT: opening while idle; TRVZB: CLOSING degree
local ATTR_ACCURACY = 0x6011   -- int16, 0.01 °C, -20..-100 (opening hysteresis)
-- tempAccuracy option keys (must match ^\w+$) -> 0x6011 value
local ACCURACY_RAW = { p02 = -20, p04 = -40, p06 = -60, p08 = -80, p10 = -100 }

-- Other valve settings in 0xFC11 (both models)
local ATTR_CHILD_LOCK = 0x0000  -- boolean
local ATTR_SCREEN_DIR = 0x0021  -- uint8: 0/1/2/3 = 0/90/180/270 degrees
local ATTR_OPEN_WINDOW = 0x6000 -- boolean
local SCREEN_DIR_RAW = { r0 = 0, r90 = 1, r180 = 2, r270 = 3 }
local LOCAL_CALIBRATION_MAX = 10 -- °C, range shared by both models (TRVZB accepts up to 12.7)
-- An earlier version could move a valve to a profile with an open-window switch; move it back.
local PROFILE_BASE = "sonoff-trvzb-ext"

-- Supported valves. Both share 0x600D/0x600E; they differ in the PID attribute and in the
-- meaning of 0x600C.
local TRV_MODELS = {
  ["TRVZB"] = {
    setpoint_min = 4, setpoint_max = 35,
    pid_attr = 0x6017, pid_type = "Bitmap8", pid_on = 0x02, pid_off = 0x00, -- smartTempControl
    idle_is_closing = true,
  },
  ["TRV-ZBT"] = {
    setpoint_min = 5, setpoint_max = 30,
    pid_attr = 0x6013, pid_type = "Enum8", pid_on = 0x02, pid_off = 0x01, -- temperatureControlMode
    idle_is_closing = false,
  },
}
local SETPOINT_STEP = 0.5

-- TRV-ZBT also reports its work mode in 0xFC11/0x0018 (as in the official SmartThings driver).
local ATTR_WORK_MODE = 0x0018
local WORK_MODE_TO_MODE = { [0x01] = "off", [0x03] = "heat", [0x04] = "auto", [0x05] = "heat" }

-- Custom device preferences (localized) live in this namespace; the standard "tempOffset"
-- preference has no namespace. See preferences/ and tools/create-preferences.ps1.
local PREF_NS = "cloudevent55845."

local FIELD_RAW_TEMP = "raw_temp"     -- last raw sensor reading (°C), before calibration
local FIELD_SYNC_TIMER = "sync_timer"
local DEFAULT_SYNC_MIN = 10           -- default resend interval (syncInterval preference)
local MIN_RESEND_S = 300              -- do not resend an unchanged value more often than this

local MODE_FROM_ZB = { [0] = "off", [1] = "auto", [4] = "heat" }
local MODE_TO_ZB = { off = 0, auto = 1, heat = 4 }

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

-- Value of a custom (namespaced) preference.
local function pref(device, name)
  return device.preferences[PREF_NS .. name]
end

-- Same, from a preferences table (e.g. the previous values in infoChanged).
local function pref_of(prefs, name)
  return prefs[PREF_NS .. name]
end

local function on_off(on)
  return on and "on" or "off"
end

local function trv_model(device)
  return TRV_MODELS[device:get_model()]
end

local function is_trv(device)
  return trv_model(device) ~= nil
end

local function write_sonoff_attr(device, attr_id, data_type, value)
  if MFG_CODE then
    return cluster_base.write_manufacturer_specific_attribute(
      device, SONOFF_CLUSTER, attr_id, MFG_CODE, data_type, value)
  end
  return cluster_base.write_attribute(
    device, data_types.ClusterId(SONOFF_CLUSTER), data_types.AttributeId(attr_id), data_type(value))
end

-- Temperature sensors handled by this driver (an Edge driver only sees its own devices).
local function sensors(driver)
  local list = {}
  for _, d in ipairs(driver:get_devices()) do
    if not is_trv(d) then table.insert(list, d) end
  end
  table.sort(list, function(a, b) return (a.label or "") < (b.label or "") end)
  return list
end

-- Number assigned in the sensor's own settings ("n1".."n8"), nil = none.
local function sensor_number(sensor)
  return tonumber(string.match(pref(sensor, "sensorNumber") or "", "^n(%d)$"))
end

-- Sensor assigned to a valve by its sensorSlot preference: "s1".."s8" = the sensor with that
-- number, "auto" = the only sensor on this driver.
local function sensor_for_trv(driver, trv)
  local all = sensors(driver)
  local wanted = tonumber(string.match(pref(trv, "sensorSlot") or "", "^s(%d)$"))
  if wanted == nil then
    return (#all == 1) and all[1] or nil
  end
  local found = nil
  for _, d in ipairs(all) do
    if sensor_number(d) == wanted then
      if found then
        log.warn(string.format("several sensors have number %d, using '%s'", wanted, found.label))
        break
      end
      found = d
    end
  end
  return found
end

local function log_sensor_numbering(driver)
  for _, d in ipairs(sensors(driver)) do
    local n = sensor_number(d)
    log.info(string.format("sensor %s = %s (offset %+.1f °C)", n and tostring(n) or "without number",
      d.label or d.id, d.preferences.tempOffset or 0))
  end
end

-- Sensor reading with the sensor's tempOffset applied (°C, rounded to 0.01).
local function calibrated(sensor, raw_c)
  return math.floor((raw_c + (sensor.preferences.tempOffset or 0)) * 100 + 0.5) / 100
end

-- Raw sensor reading. Without a stored one (e.g. right after a driver update) fall back to the
-- last value emitted by this driver, which is raw as well.
local function raw_sensor_temp(sensor)
  local raw = sensor:get_field(FIELD_RAW_TEMP)
  if raw ~= nil then return raw end
  local shown = sensor:get_latest_state("main", capabilities.temperatureMeasurement.ID,
    capabilities.temperatureMeasurement.temperature.NAME)
  if shown == nil then return nil end
  sensor:set_field(FIELD_RAW_TEMP, shown, { persist = true })
  return shown
end

local function set_sensor_select(trv)
  local external = pref(trv, "useExternal") ~= false
  log.info(string.format("[%s] temperature source: %s", trv.label, external and "external" or "internal"))
  trv:send(write_sonoff_attr(trv, ATTR_SENSOR_SELECT, data_types.Uint8, external and 1 or 0))
end

-- Regulation settings. changed: set of changed preference names, nil = send all
-- (configuration / driver switch).
local function apply_valve_settings(trv, changed)
  local m = trv_model(trv)
  local function want(name) return changed == nil or changed[name] end

  if want("smartControl") then
    local on = pref(trv, "smartControl") ~= false
    log.info(string.format("[%s] smart control (PID): %s", trv.label, on_off(on)))
    trv:send(write_sonoff_attr(trv, m.pid_attr, data_types[m.pid_type], on and m.pid_on or m.pid_off))
  end
  local open = pref(trv, "valveOpen")
  if want("valveOpen") and open ~= nil then
    log.info(string.format("[%s] valve opening while heating: %d %%", trv.label, open))
    trv:send(write_sonoff_attr(trv, ATTR_VALVE_OPEN, data_types.Uint8, open))
  end
  local idle = pref(trv, "valveIdle")
  if want("valveIdle") and idle ~= nil then
    local raw = m.idle_is_closing and (100 - idle) or idle
    log.info(string.format("[%s] valve opening while idle: %d %% (0x600C = %d)", trv.label, idle, raw))
    trv:send(write_sonoff_attr(trv, ATTR_VALVE_IDLE, data_types.Uint8, raw))
  end
  local raw_acc = ACCURACY_RAW[pref(trv, "tempAccuracy")]
  if want("tempAccuracy") and raw_acc then
    log.info(string.format("[%s] temperature accuracy: %.1f °C", trv.label, raw_acc / 100))
    trv:send(write_sonoff_attr(trv, ATTR_ACCURACY, data_types.Int16, raw_acc))
  end
end

-- Child lock, screen orientation and built-in sensor calibration.
-- changed: set of changed preference names, nil = send all.
local function apply_device_settings(trv, changed)
  local function want(name) return changed == nil or changed[name] end

  if want("childLock") then
    local on = pref(trv, "childLock") == true
    log.info(string.format("[%s] child lock: %s", trv.label, on_off(on)))
    trv:send(write_sonoff_attr(trv, ATTR_CHILD_LOCK, data_types.Boolean, on))
  end
  local dir = SCREEN_DIR_RAW[pref(trv, "screenDirection")]
  if want("screenDirection") and dir then
    log.info(string.format("[%s] screen orientation: %d°", trv.label, dir * 90))
    trv:send(write_sonoff_attr(trv, ATTR_SCREEN_DIR, data_types.Uint8, dir))
  end
  if want("localTempCalibration") then
    local c = pref(trv, "localTempCalibration") or 0
    c = math.max(-LOCAL_CALIBRATION_MAX, math.min(LOCAL_CALIBRATION_MAX, c))
    local raw = math.floor(c * 10 + 0.5) -- int8, 0.1 °C
    log.info(string.format("[%s] built-in sensor calibration: %+.1f °C", trv.label, raw / 10))
    trv:send(Thermostat.attributes.LocalTemperatureCalibration:write(trv, raw))
  end
end

local function write_open_window(trv, on)
  log.info(string.format("[%s] open window detection: %s", trv.label, on_off(on)))
  trv:send(write_sonoff_attr(trv, ATTR_OPEN_WINDOW, data_types.Boolean, on))
end

local function ensure_base_profile(trv)
  if trv:supports_capability(capabilities.switch) then
    log.info(string.format("[%s] switching back to profile %s", trv.label, PROFILE_BASE))
    trv:try_update_metadata({ profile = PROFILE_BASE })
  end
end

-- Send the sensor temperature to the valve.
-- temp: reading in °C (nil = take the assigned sensor's last reading), force: skip rate limit.
local function push_ext_temp(driver, trv, temp, force)
  if pref(trv, "useExternal") == false then return end
  if temp == nil then
    local sensor = sensor_for_trv(driver, trv)
    if sensor == nil then
      log.warn(string.format("[%s] no temperature sensor found (check the valve's sensor setting)", trv.label))
      return
    end
    local raw_c = raw_sensor_temp(sensor)
    if raw_c == nil then return end
    temp = calibrated(sensor, raw_c)
  end

  local raw = math.floor(temp * 100 + 0.5)
  raw = math.max(0, math.min(9990, raw))

  local now = os.time()
  local last_raw = trv:get_field("ext_raw")
  local last_ts = trv:get_field("ext_ts") or 0
  if not force and last_raw == raw and (now - last_ts) < MIN_RESEND_S then return end

  log.info(string.format("[%s] external temperature -> %.2f °C", trv.label, raw / 100))
  trv:send(write_sonoff_attr(trv, ATTR_EXT_TEMP, data_types.Int16, raw))
  trv:set_field("ext_raw", raw)
  trv:set_field("ext_ts", now)
end

---------------------------------------------------------------------------
-- Valve reports
---------------------------------------------------------------------------

local function local_temp_handler(driver, device, value)
  if value.value == -32768 then return end -- 0x8000 = no reading
  device:emit_event(capabilities.temperatureMeasurement.temperature({ value = value.value / 100, unit = "C" }))
end

local function setpoint_handler(driver, device, value)
  device:emit_event(capabilities.thermostatHeatingSetpoint.heatingSetpoint({ value = value.value / 100, unit = "C" }))
end

local function system_mode_handler(driver, device, value)
  local mode = MODE_FROM_ZB[value.value]
  if mode then device:emit_event(capabilities.thermostatMode.thermostatMode(mode)) end
end

local function running_state_handler(driver, device, value)
  local heating = (value.value & 0x0001) ~= 0
  device:emit_event(capabilities.thermostatOperatingState.thermostatOperatingState(heating and "heating" or "idle"))
end

local function battery_handler(driver, device, value)
  local pct = math.max(0, math.min(100, math.floor(value.value / 2 + 0.5)))
  device:emit_event(capabilities.battery.battery(pct))
end

local function sonoff_write_response_handler(driver, device, zb_rx)
  log.info(string.format("[%s] 0xFC11 write response: %s", device.label, zb_rx.body.zcl_body:pretty_print()))
end

-- 0x600E report/read: which temperature source the valve actually uses.
local function sensor_select_handler(driver, device, value)
  local v = value.value
  log.info(string.format("[%s] 0x600E temperature source = %d (%s)", device.label, v,
    SENSOR_SELECT_NAMES[v] or "unknown"))
  -- 2 = the valve considers the external sensor offline; resend the current value now
  if v == 2 and pref(device, "useExternal") ~= false then
    push_ext_temp(driver, device, nil, true)
  end
end

local function work_mode_handler(driver, device, value)
  local mode = WORK_MODE_TO_MODE[value.value]
  if mode then device:emit_event(capabilities.thermostatMode.thermostatMode(mode)) end
end

local function ext_temp_report_handler(driver, device, value)
  log.info(string.format("[%s] valve 0x600D = %.2f °C", device.label, value.value / 100))
end

---------------------------------------------------------------------------
-- Sensor reports
---------------------------------------------------------------------------

-- Show the sensor temperature and forward it (calibrated) to the valves that use the sensor.
-- The sensor itself gets the RAW reading: the SmartThings platform adds the standard
-- tempOffset preference to the displayed value on its own (adding it here would double it).
local function publish_sensor_temp(driver, sensor, force)
  local raw = raw_sensor_temp(sensor)
  if raw == nil then return end
  -- state_change: emit even an unchanged value so the platform re-applies the offset
  sensor:emit_event(capabilities.temperatureMeasurement.temperature({ value = raw, unit = "C" },
    { state_change = true }))
  local temp = calibrated(sensor, raw)
  for _, d in ipairs(driver:get_devices()) do
    if is_trv(d) then
      local s = sensor_for_trv(driver, d)
      if s and s.id == sensor.id then push_ext_temp(driver, d, temp, force) end
    end
  end
end

local function sensor_temp_handler(driver, device, value)
  if is_trv(device) then return end
  if value.value == -32768 then return end
  device:set_field(FIELD_RAW_TEMP, value.value / 100, { persist = true })
  publish_sensor_temp(driver, device, false)
end

local function humidity_handler(driver, device, value)
  device:emit_event(capabilities.relativeHumidityMeasurement.humidity(math.floor(value.value / 100 + 0.5)))
end

---------------------------------------------------------------------------
-- App commands
---------------------------------------------------------------------------

local function read_trv_state(device)
  device:send(Thermostat.attributes.LocalTemperature:read(device))
  device:send(Thermostat.attributes.OccupiedHeatingSetpoint:read(device))
  device:send(Thermostat.attributes.SystemMode:read(device))
  device:send(Thermostat.attributes.ThermostatRunningState:read(device))
  device:send(cluster_base.read_attribute(device, data_types.ClusterId(SONOFF_CLUSTER),
    data_types.AttributeId(ATTR_SENSOR_SELECT)))
end

local function set_heating_setpoint(driver, device, cmd)
  local m = trv_model(device)
  local sp = math.max(m.setpoint_min, math.min(m.setpoint_max, cmd.args.setpoint))
  sp = math.floor(sp / SETPOINT_STEP + 0.5) * SETPOINT_STEP -- the valve accepts 0.5 °C steps
  device:send(Thermostat.attributes.OccupiedHeatingSetpoint:write(device, math.floor(sp * 100 + 0.5)))
  device.thread:call_with_delay(2, function()
    device:send(Thermostat.attributes.OccupiedHeatingSetpoint:read(device))
  end)
end

local function write_mode(device, mode)
  local zb = MODE_TO_ZB[mode]
  if zb == nil then return end
  device:send(Thermostat.attributes.SystemMode:write(device, zb))
  device.thread:call_with_delay(2, function()
    device:send(Thermostat.attributes.SystemMode:read(device))
  end)
end

local function refresh(driver, device)
  if is_trv(device) then
    read_trv_state(device)
    device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:read(device))
    push_ext_temp(driver, device, nil, true)
  else
    -- sleepy sensor: answers on its next wake-up, or not at all
    device:send(TemperatureMeasurement.attributes.MeasuredValue:read(device))
  end
end

---------------------------------------------------------------------------
-- Lifecycle
---------------------------------------------------------------------------

local function emit_trv_static_attrs(device)
  device:emit_event(capabilities.thermostatMode.supportedThermostatModes(
    { "off", "heat", "auto" }, { visibility = { displayed = false } }))
  device:emit_event(capabilities.thermostatHeatingSetpoint.heatingSetpointRange(
    { value = { minimum = trv_model(device).setpoint_min, maximum = trv_model(device).setpoint_max,
      step = SETPOINT_STEP }, unit = "C" },
    { visibility = { displayed = false } }))
end

local function added(driver, device)
  if is_trv(device) then emit_trv_static_attrs(device) end
end

local function do_configure(driver, device)
  local hub = driver.environment_info.hub_zigbee_eui
  if is_trv(device) then
    device:send(device_management.build_bind_request(device, Thermostat.ID, hub))
    device:send(device_management.build_bind_request(device, PowerConfiguration.ID, hub))
    device:send(Thermostat.attributes.LocalTemperature:configure_reporting(device, 30, 600, 10))
    device:send(Thermostat.attributes.OccupiedHeatingSetpoint:configure_reporting(device, 1, 600, 10))
    device:send(Thermostat.attributes.SystemMode:configure_reporting(device, 1, 600))
    device:send(Thermostat.attributes.ThermostatRunningState:configure_reporting(device, 1, 600))
    device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:configure_reporting(device, 3600, 21600, 2))
    set_sensor_select(device)
    apply_valve_settings(device, nil)
    apply_device_settings(device, nil)
    local window = pref(device, "openWindow")
    if window ~= nil then write_open_window(device, window) end
    ensure_base_profile(device)
    read_trv_state(device)
    device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:read(device))
    push_ext_temp(driver, device, nil, true)
  else
    device:send(device_management.build_bind_request(device, TemperatureMeasurement.ID, hub))
    device:send(device_management.build_bind_request(device, RelativeHumidity.ID, hub))
    device:send(device_management.build_bind_request(device, PowerConfiguration.ID, hub))
    device:send(TemperatureMeasurement.attributes.MeasuredValue:configure_reporting(device, 30, 600, 10))
    device:send(RelativeHumidity.attributes.MeasuredValue:configure_reporting(device, 60, 3600, 100))
    device:send(PowerConfiguration.attributes.BatteryPercentageRemaining:configure_reporting(device, 3600, 21600, 2))
  end
end

-- Resend interval in seconds, from the syncInterval preference (1..60 min).
local function sync_interval_s(trv)
  local m = tonumber(pref(trv, "syncInterval")) or DEFAULT_SYNC_MIN
  m = math.max(1, math.min(60, math.floor(m)))
  return m * 60
end

-- (Re)starts the periodic resend that keeps the valve from falling back to its internal sensor.
local function schedule_sync(driver, trv)
  local old = trv:get_field(FIELD_SYNC_TIMER)
  if old then trv.thread:cancel_timer(old) end
  local interval = sync_interval_s(trv)
  local timer = trv.thread:call_on_schedule(interval, function()
    push_ext_temp(driver, trv, nil, true)
  end, "ext-temp-sync")
  trv:set_field(FIELD_SYNC_TIMER, timer)
  log.info(string.format("[%s] temperature sync every %d min", trv.label, interval // 60))
end

local function init(driver, device)
  if is_trv(device) then
    -- 'added' does not always run after a driver switch
    emit_trv_static_attrs(device)
    log_sensor_numbering(driver)
    schedule_sync(driver, device)
  else
    -- re-emit the last reading so the current offset is applied (e.g. after a driver update)
    publish_sensor_temp(driver, device, false)
  end
end

-- Names of the preferences (without namespace) whose value differs between two tables.
local function changed_prefs(old, device, names)
  local changed, any = {}, false
  for _, name in ipairs(names) do
    if pref_of(old, name) ~= pref(device, name) then changed[name] = true; any = true end
  end
  return any and changed or nil
end

local function sensor_info_changed(driver, device, old)
  if old.tempOffset ~= device.preferences.tempOffset then
    -- new offset: re-emit the last reading and forward it right away
    log.info(string.format("[%s] offset: %+.1f °C", device.label, device.preferences.tempOffset or 0))
    publish_sensor_temp(driver, device, true)
  end
  if pref_of(old, "sensorNumber") ~= pref(device, "sensorNumber") then
    -- a new number changes the assignment: valves get the temperature of their new sensor
    log_sensor_numbering(driver)
    for _, d in ipairs(driver:get_devices()) do
      if is_trv(d) then push_ext_temp(driver, d, nil, true) end
    end
  end
end

local function trv_info_changed(driver, device, old)
  local source_changed = pref_of(old, "useExternal") ~= pref(device, "useExternal")
  local slot_changed = pref_of(old, "sensorSlot") ~= pref(device, "sensorSlot")

  if source_changed then set_sensor_select(device) end
  if pref_of(old, "syncInterval") ~= pref(device, "syncInterval") then schedule_sync(driver, device) end
  if slot_changed then
    local s = sensor_for_trv(driver, device)
    log.info(string.format("[%s] sensor (%s): %s", device.label, tostring(pref(device, "sensorSlot")),
      s and s.label or "none"))
  end

  local valve = changed_prefs(old, device, { "smartControl", "valveOpen", "valveIdle", "tempAccuracy" })
  if valve then apply_valve_settings(device, valve) end
  local settings = changed_prefs(old, device, { "childLock", "screenDirection", "localTempCalibration" })
  if settings then apply_device_settings(device, settings) end
  local window = pref(device, "openWindow")
  if pref_of(old, "openWindow") ~= window and window ~= nil then write_open_window(device, window) end

  if source_changed or slot_changed then push_ext_temp(driver, device, nil, true) end
end

local function info_changed(driver, device, event, args)
  local old = (args and args.old_st_store and args.old_st_store.preferences) or {}
  if is_trv(device) then
    trv_info_changed(driver, device, old)
  else
    sensor_info_changed(driver, device, old)
  end
end

---------------------------------------------------------------------------

local driver_template = {
  health_check = false, -- being retired by SmartThings (warning in the logs)
  supported_capabilities = {
    capabilities.temperatureMeasurement,
    capabilities.thermostatHeatingSetpoint,
    capabilities.thermostatMode,
    capabilities.thermostatOperatingState,
    capabilities.relativeHumidityMeasurement,
    capabilities.battery,
    capabilities.refresh,
  },
  zigbee_handlers = {
    attr = {
      [Thermostat.ID] = {
        [Thermostat.attributes.LocalTemperature.ID] = local_temp_handler,
        [Thermostat.attributes.OccupiedHeatingSetpoint.ID] = setpoint_handler,
        [Thermostat.attributes.SystemMode.ID] = system_mode_handler,
        [Thermostat.attributes.ThermostatRunningState.ID] = running_state_handler,
      },
      [TemperatureMeasurement.ID] = {
        [TemperatureMeasurement.attributes.MeasuredValue.ID] = sensor_temp_handler,
      },
      [RelativeHumidity.ID] = {
        [RelativeHumidity.attributes.MeasuredValue.ID] = humidity_handler,
      },
      [PowerConfiguration.ID] = {
        [PowerConfiguration.attributes.BatteryPercentageRemaining.ID] = battery_handler,
      },
      [SONOFF_CLUSTER] = {
        [ATTR_SENSOR_SELECT] = sensor_select_handler,
        [ATTR_EXT_TEMP] = ext_temp_report_handler,
        [ATTR_WORK_MODE] = work_mode_handler,
      },
    },
    global = {
      [SONOFF_CLUSTER] = {
        [0x04] = sonoff_write_response_handler, -- Write Attributes Response
      },
    },
  },
  capability_handlers = {
    [capabilities.thermostatHeatingSetpoint.ID] = {
      [capabilities.thermostatHeatingSetpoint.commands.setHeatingSetpoint.NAME] = set_heating_setpoint,
    },
    [capabilities.thermostatMode.ID] = {
      [capabilities.thermostatMode.commands.setThermostatMode.NAME] = function(d, dev, cmd) write_mode(dev, cmd.args.mode) end,
      [capabilities.thermostatMode.commands.heat.NAME] = function(d, dev) write_mode(dev, "heat") end,
      [capabilities.thermostatMode.commands.off.NAME] = function(d, dev) write_mode(dev, "off") end,
      [capabilities.thermostatMode.commands.auto.NAME] = function(d, dev) write_mode(dev, "auto") end,
    },
    [capabilities.refresh.ID] = {
      [capabilities.refresh.commands.refresh.NAME] = refresh,
    },
  },
  lifecycle_handlers = {
    added = added,
    init = init,
    doConfigure = do_configure,
    -- a switch from another driver does not run doConfigure: binds, reporting, sensor select
    driverSwitched = do_configure,
    infoChanged = info_changed,
  },
}

local driver = ZigbeeDriver("sonoff-trvzb-ext", driver_template)
driver:run()
