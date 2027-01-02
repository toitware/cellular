// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.
import cellular.modules.simcom.sim800l show Sim800l
import expect show *
import gpio
import log

import .fake-modem

/**
Tests that the driver finds a modem that is running, and turns on one that isn't.
*/
main:
  test --is-running
  test --no-is-running

test --is-running/bool:
  was-running := is-running
  // The IP state of a modem that was connected before the program was restarted.
  is-initial := not is-running
  modem := FakeModem:: | command/string |
    if not is-running: null
    else if command == "AT+CIPSHUT":
      is-initial = true
      "SHUT OK"
    else if command == "AT+CIPMUX=1": is-initial ? "OK" : "ERROR"
    else if command == "AT+COPS=0,2":
      // An already-registered modem doesn't emit a new +CGREG URC.
      was-running ? "OK" : "OK\r\n\r\n+CGREG: 1"
    else if command == "AT+CGREG?":
      was-running ? "+CGREG: 2,5\r\n\r\nOK" : "+CGREG: 2,2\r\n\r\nOK"
    else: "OK"
  pulses := 0
  // A pulse on the PWRKEY pin toggles the power.
  pwrkey := gpio.VirtualPin:: | level/int |
    if level == 1:
      pulses++
      is-running = not is-running
  driver := Sim800l modem (log.default.with-level log.ERROR-LEVEL) --pwrkey=pwrkey --baud-rates=null
  try:
    with-timeout --ms=10_000: driver.wait-for-ready
    expect is-running
    expect-equals (was-running ? 0 : 1) pulses
    with-timeout --ms=10_000: driver.connect
  finally:
    driver.at-session_.close
    modem.close
