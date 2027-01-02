// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.
import cellular.modules.ublox.sara-r4 show SaraR4
import cellular.modules.ublox.sara-r5 show SaraR5
import expect show *
import log
import monitor
import net

import .fake-modem

ADDRESS ::= net.SocketAddress (net.IpAddress.parse "10.0.0.1") 80

main:
  test-refused-connects
  test-refused-async-connects
  test-one-connect-at-a-time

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

/** The modem accepts the command, and reports the error later. */
test-refused-async-connects:
  error := 111  // Connection refused.
  open-ids := {}
  modem/FakeModem? := null
  modem = FakeModem:: | command/string |
    if command.starts-with "AT+USOCR":
      id := 0
      while open-ids.contains id: id++
      if id > 6:
        "ERROR"
      else:
        open-ids.add id
        "+USOCR: $id\r\n\r\nOK"
    else if command.starts-with "AT+USOCO":
      id := int.parse command["AT+USOCO=".size .. command.index-of ","]
      modem.send "+UUSOCO: $id,$error" --delay=(Duration --ms=20)
      "OK"
    else if command.starts-with "AT+USOCL":
      parts := command["AT+USOCL=".size ..].split ","
      open-ids.remove (int.parse parts[0])
      "OK"
    else: "OK"
  driver := SaraR4 modem (log.default.with-level log.INFO-LEVEL)
      --uart-baud-rates=[115_200]
      --is-always-online
  try:
    network := driver.network-interface
    // The modem has seven sockets.
    10.repeat:
      expect-throw "CONNECT_FAILED: 111":
        with-timeout --ms=5_000: network.tcp-connect ADDRESS
      expect open-ids.is-empty
      expect driver.sockets_.is-empty
    error = 0
    socket := with-timeout --ms=5_000: network.tcp-connect ADDRESS
    expect-equals 1 open-ids.size
    socket.close
    expect open-ids.is-empty
  finally:
    driver.at-session_.close
    modem.close

/** The modem refuses to connect a socket while another one is still connecting. */
test-one-connect-at-a-time:
  next-id := 0
  connecting := null
  refused := 0
  modem := FakeModem:: | command/string |
    if command.starts-with "AT+USOCR":
      "+USOCR: $(next-id++)\r\n\r\nOK"
    else if command.starts-with "AT+USOCO":
      if connecting:
        refused++
        "ERROR"
      else:
        // The result of the connection never arrives.
        connecting = int.parse command["AT+USOCO=".size .. command.index-of ","]
        "OK"
    else if command.starts-with "AT+USOCL":
      if command["AT+USOCL=".size ..].starts-with "$connecting": connecting = null
      "OK"
    else: "OK"
  driver := SaraR4 modem (log.default.with-level log.INFO-LEVEL)
      --uart-baud-rates=[115_200]
      --is-always-online
  try:
    network := driver.network-interface
    done := monitor.Semaphore
    3.repeat: | index/int |
      task::
        catch: with-timeout --ms=(500 * (index + 1)): network.tcp-connect ADDRESS
        critical-do: done.up
    3.repeat: with-timeout --ms=10_000: done.down
    expect-equals 0 refused
    expect-null connecting
  finally:
    driver.at-session_.close
    modem.close
