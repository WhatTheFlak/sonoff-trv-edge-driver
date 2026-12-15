# SONOFF TRV with external sensor

A SmartThings Edge driver that makes a SONOFF **TRVZB** or **TRV-ZBT** radiator valve regulate
by an external Zigbee temperature sensor (e.g. SONOFF **SNZB-02P**) instead of its built-in one.

A valve mounted on a radiator measures the air right next to the heat source, so it shuts off
early and the room stays cold. These valves can take the room temperature from an external
sensor, but SmartThings has no built-in way to feed it. This driver forwards the sensor reading
to the valve **locally on the hub**, with no routines, no cloud and no extra hub or bridge.

## Features

- Forwards the sensor temperature to the valve on every sensor report, and resends it
  periodically so the valve never falls back to its internal sensor.
- Several valves and sensors on one hub: each sensor gets a number, each valve picks a number.
- Sensor calibration: the offset is applied both to the displayed value and to the value the
  valve receives.
- Valve settings that are not available in the stock driver:
  - smart temperature control (PID) on/off;
  - valve opening while heating and while idle;
  - temperature accuracy (hysteresis);
  - child lock;
  - open window detection;
  - screen orientation;
  - built-in sensor calibration.
- The dashboard card shows the heating setpoint. Mode, operating state and battery are in the
  device view.
- Settings are shown in English, or in Polish when the phone uses Polish.

## Supported devices

| Device | Role |
| --- | --- |
| SONOFF TRVZB (firmware 1.2.1 or newer) | valve |
| SONOFF TRV-ZBT | valve |
| SONOFF SNZB-02P | temperature and humidity sensor |
| any Zigbee sensor with the Temperature Measurement cluster (0x0402) | temperature sensor |

The sensor must be a Zigbee device on the same hub. Wi-Fi, Matter and cloud sensors cannot be
used, because an Edge driver only sees its own devices.

## Installation

1. Open the channel invitation: <https://bestow-regional.api.smartthings.com/invite/QrjpGL6Na4lq>
2. Enroll your hub and install **SONOFF TRV with external sensor**.
3. In the SmartThings app, on each device: ⋮ → *Driver* → *Select different driver* →
   **SONOFF TRV with external sensor**.
   - Switch the sensor first, then the valve.
   - The SNZB-02P sleeps: press its button briefly after switching, so it picks up the
     reporting configuration.

Newly paired devices with a matching fingerprint get this driver automatically.

## Setup

**One valve, one sensor:** nothing to do. The valve's *Temperature sensor* setting defaults to
*Automatic*, which uses the only sensor on the driver.

**Several valves or sensors:**

1. On each sensor, set *Sensor number* to a unique number (1–8).
2. On each valve, set *Temperature sensor* to *Sensor N*.

Several valves can use the same sensor.

## Settings

### Valve

| Setting | Description |
| --- | --- |
| External temperature sensor | Regulate by the external sensor (default) or by the built-in one. |
| Temperature sensor | *Automatic* or *Sensor 1–8*. |
| Temperature sync interval (min) | 1–60, default 10. How often the temperature is resent even when unchanged; changes are sent immediately. |
| Smart temperature control (PID) | The valve chooses the opening degree itself (default on). |
| Valve opening while heating (%) | With PID off. Lower = gentler heating. |
| Valve opening while idle (%) | With PID off. 0 = closed when not heating. |
| Temperature accuracy (hysteresis) | With PID off. 0.2–1.0 °C below the setpoint before the valve opens. |
| Child lock | Disables the buttons on the valve. |
| Open window detection | Stops heating after a drop of more than 1.5 °C within 5 minutes. |
| Screen orientation | 0°, 90°, 180° or 270°. |
| Built-in sensor calibration (°C) | −10 to +10. Only matters when the external sensor is off. |

### Sensor

| Setting | Description |
| --- | --- |
| Temperature offset | Correction added to the reading; the valve receives the corrected value. |
| Sensor number | *None* or 1–8, matched by the valves' *Temperature sensor* setting. |

## Troubleshooting

Run `smartthings edge:drivers:logcat` and look for:

| Log line | Meaning |
| --- | --- |
| `sensor 1 = Living room (offset +0.0 °C)` | Current sensor numbering, logged at start. |
| `[Valve] external temperature -> 21.40 °C` | The driver sent the temperature to the valve. |
| `[Valve] 0xFC11 write response: ... SUCCESS` | The valve accepted a setting or temperature. |
| `[Valve] 0x600E temperature source = 1 (external)` | The valve uses the external sensor. |
| `... = 2 (external offline ...)` | The valve stopped trusting the sensor. The driver resends the temperature at once. |
| `[Valve] no temperature sensor found` | No sensor matches the valve's *Temperature sensor* setting. |

After a minute or two the valve's own temperature in the app should match the sensor, because
the valve reports the external temperature as its own.

## Building from source

Requires the [SmartThings CLI](https://github.com/SmartThingsCommunity/smartthings-cli).

The custom settings and the dashboard card are stored in a SmartThings account, so a fork must
create its own copies once.

1. Create the device preferences and their translations. Run this from the repository root:

   ```powershell
   & .\tools\create-preferences.ps1
   ```

   They are created in your account's namespace (shown in the output, e.g.
   `yournamespace12345.childLock`).
2. Replace `cloudevent55845` with your namespace:
   - in `sonoff-trvzb-ext/profiles/*.yml`;
   - in `PREF_NS` in `sonoff-trvzb-ext/src/init.lua`.
3. Create the dashboard card presentation:

   ```powershell
   smartthings presentation:device-config:create -i capabilities\trv-device-config.json -j
   ```

   Put the returned `presentationId` into `metadata.vid` in
   `sonoff-trvzb-ext/profiles/sonoff-trvzb-ext.yml`.
4. Package the driver and install it through your own channel:

   ```powershell
   smartthings edge:drivers:package sonoff-trvzb-ext
   smartthings edge:channels:create
   smartthings edge:channels:assign
   smartthings edge:channels:enroll
   smartthings edge:drivers:install
   ```

### Repository layout

| Path | Contents |
| --- | --- |
| `sonoff-trvzb-ext/` | The driver package: `config.yml`, `fingerprints.yml`, `profiles/`, `src/init.lua` |
| `preferences/` | Definitions of the custom settings, with translations in `translations/` |
| `capabilities/trv-device-config.json` | Dashboard card presentation of the valve |
| `tools/create-preferences.ps1` | Creates the settings and their translations in a SmartThings account |

### How it works

The valves expose their settings in the SONOFF manufacturer cluster `0xFC11`, written without a
manufacturer code. Attribute ids follow Zigbee2MQTT (`zigbee-herdsman-converters`,
`src/devices/sonoff.ts`).

| Attribute | Meaning |
| --- | --- |
| `0x600E` | Temperature source: 0 = internal, 1 = external |
| `0x600D` | External temperature, int16 in 0.01 °C |
| `0x6013` (TRV-ZBT) / `0x6017` (TRVZB) | PID control |
| `0x600B`, `0x600C`, `0x6011` | Valve opening while heating, while idle, and hysteresis |
| `0x0000`, `0x0021`, `0x6000` | Child lock, screen orientation, open window detection |

The built-in sensor calibration uses the standard Thermostat attribute
`LocalTemperatureCalibration`.

If a valve rejects writes with `UNSUPPORTED_ATTRIBUTE`, set `MFG_CODE = 0x1286` in
`src/init.lua`.

## License

[MIT](LICENSE)

This project is not affiliated with SONOFF/ITEAD or Samsung SmartThings.
