# zigbee_new_models — SONOFF TRV-ZBT and SNZB-02UL (Odoo #2225)

Outcome checks on a device that has one of the two models paired. No device
paired: every test SKIPs with that reason.

- ZNM-01 each placed TRV-ZBT / SNZB-02UL has a row in `/share/ga-rooms.json` with
  the sensor_type the heating add-ons filter on. A model absent from ga_manager's
  MODEL_SENSOR_TYPE is skipped from that file (the room engine never sees it).
- ZNM-02 a paired TRV-ZBT is not named silent by `ga.valve_mqtt_freshness` and its
  `climate.<ieee>` entity is not unavailable. Red before the change: the check only
  knew the TRVZB's `valve_opening_degree`.
- ZNM-03 a paired SNZB-02UL has a numeric `sensor.<ieee>_temperature` updated within
  `ZNM_FRESH_S` (default 7200 s).

`selftest.sh` drives the live `test.sh` over `fixtures/` (synthetic IEEEs): base is
the finished device, the must-fail-* directories hold only the files that differ.
CI: lint.yml runs it. On a device: `sh run_all.sh zigbee_new_models`.
