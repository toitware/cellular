// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.
import cellular.modules.quectel.bg96 show BG96
import expect show *
import log
import monitor
import net
import net.tcp
import net.udp

import .fake-modem

ADDRESS ::= net.SocketAddress (net.IpAddress.parse "10.0.0.1") 80

/**
Tests that tasks don't wait forever if the modem crashes or loses its power.
*/
main:
  is-silent := false
  modem/FakeModem? := null
  modem = FakeModem:: | command/string |
    if is-silent: null
    else:
      if command.starts-with "AT+QIOPEN" and command.contains "\"TCP\"":
        modem.send "+QIOPEN: 0,0" --delay=(Duration --ms=20)
      "OK"

  driver := BG96 modem (log.default.with-level log.INFO-LEVEL) --baud-rates=null --is-always-online
  try:
    network := driver.network-interface
    tcp-socket := network.tcp-connect ADDRESS
    udp-socket := network.udp-open

    errors := monitor.Channel 2
    task --background:: errors.send (catch: tcp-socket.in.read)
    task --background:: errors.send (catch: udp-socket.receive)

    // A few missing answers are not a problem.
    is-silent = true
    sleep --ms=8_000
    is-silent = false
    sleep --ms=5_000
    expect-equals 0 errors.size
    expect-not driver.at-session_.is-closed

    is-silent = true
    with-timeout --ms=60_000:
      2.repeat: expect-not-null errors.receive
    // Nobody can use the session any more.
    expect driver.at-session_.is-closed
  finally:
    driver.at-session_.close
    modem.close
