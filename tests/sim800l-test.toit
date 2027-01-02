// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.
import cellular.modules.simcom.sim800l show Sim800l
import expect show *
import gpio
import log

import .fake-modem

/**
Tests that a reset is a pulse.

The service passes pins for which 1 is the active level, independently of the
  polarity on the board.
*/
main:
  levels := []
  modem := FakeModem:: "OK"
  driver := Sim800l modem log.default
      --rst-pin=(gpio.VirtualPin:: levels.add it)
      --baud-rates=null
  driver.reset
  expect-structural-equals [1, 0] levels
  driver.at-session_.close
  modem.close
