// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.
import cellular.modules.ublox.sara-r5 show SaraR5
import expect show *
import log
import net

import .fake-modem

ADDRESS ::= net.SocketAddress (net.IpAddress.parse "10.0.0.1") 80

main:
  test-refused-connects

test-refused-connects:
  is-refusing := true
  open-ids := {}
  modem := FakeModem:: | command/string |
    if command.starts-with "AT+USOCR":
      // The modem uses the first free ID.
      id := 0
      while open-ids.contains id: id++
      open-ids.add id
      "+USOCR: $id\r\n\r\nOK"
    else if command.starts-with "AT+USOCO":
      is-refusing ? "ERROR" : "OK"
    else if command.starts-with "AT+USOCL":
      open-ids.remove (int.parse command["AT+USOCL=".size ..])
      "OK"
    else: "OK"
  driver := SaraR5 modem (log.default.with-level log.INFO-LEVEL)
      --uart-baud-rates=[115_200]
      --is-always-online
  try:
    network := driver.network-interface
    10.repeat:
      exception := catch: with-timeout --ms=5_000: network.tcp-connect ADDRESS
      expect-not-null exception
      expect open-ids.is-empty
    is-refusing = false
    socket := network.tcp-connect ADDRESS
    expect-equals 1 open-ids.size
    socket.close
    expect open-ids.is-empty
  finally:
    driver.at-session_.close
    modem.close
