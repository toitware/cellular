// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.
import cellular.modules.quectel.bg96 show BG96
import expect show *
import log
import net
import net.tcp
import net.udp

import .fake-modem

ADDRESS ::= net.SocketAddress (net.IpAddress.parse "10.0.0.1") 80

/**
Tests that the driver recovers when the network deactivates the PDP context.
*/
main:
  is-active := true
  // Whether the context still has to be deactivated.
  is-lost := false
  has-coverage := true
  open-ids := {}
  modem/FakeModem? := null
  modem = FakeModem:: | command/string |
    parts := (command[(command.index-of "=") + 1..]).split ","
    if command.starts-with "AT+QIOPEN":
      id := int.parse parts[1]
      is-tcp := parts[2] == "\"TCP\""
      if is-active: open-ids.add id
      if is-tcp: modem.send "+QIOPEN: $id,$(is-active ? 0 : 561)" --delay=(Duration --ms=20)
      (is-active or is-tcp) ? "OK" : "ERROR"
    else if command.starts-with "AT+QICLOSE":
      id := int.parse parts[0]
      if open-ids.contains id:
        open-ids.remove id
        "OK"
      else: "ERROR"
    else if command == "AT+QIDEACT=1":
      open-ids.clear
      was-lost := is-lost
      is-lost = false
      was-lost ? "OK" : "ERROR"
    else if command == "AT+QIACT=1":
      is-active = has-coverage and not is-lost
      is-active ? "OK" : "ERROR"
    else if command.starts-with "AT+QIDEACT": "ERROR"
    else if command == "AT+QIGETERROR": "+QIGETERROR: 561,open PDP context failed\r\n\r\nOK"
    else: "OK"

  driver := BG96 modem (log.default.with-level log.INFO-LEVEL) --baud-rates=null --is-always-online
  try:
    network := driver.network-interface
    sockets := List 3: network.tcp-connect ADDRESS
    udp-socket := network.udp-open

    is-active = false
    is-lost = true
    // The argument is the ID of the context, and not the one of a socket.
    modem.send "+QIURC: \"pdpdeact\",1"
    with-timeout --ms=3_000:
      sockets.do: | socket/tcp.Socket | expect-null socket.in.read
      expect-null udp-socket.receive

    // The context can't be activated without coverage.
    has-coverage = false
    2.repeat:
      expect-not-null (catch: with-timeout --ms=5_000: network.tcp-connect ADDRESS)
    has-coverage = true
    modem.commands.clear

    // New connections work, even if the old sockets aren't closed yet.
    socket := with-timeout --ms=5_000: network.tcp-connect ADDRESS
    expect is-active
    expect-equals 1 (modem.commands.filter: it.starts-with "AT+QIDEACT").size
    expect-equals 1 (modem.commands.filter: it.starts-with "AT+QIACT").size

    // The modem doesn't know these sockets any more.
    sockets.do: | socket/tcp.Socket | catch: socket.close
    catch: udp-socket.close
    expect-equals 1 driver.sockets_.size
    socket.close
    expect driver.sockets_.is-empty
    expect open-ids.is-empty
  finally:
    driver.at-session_.close
    modem.close
