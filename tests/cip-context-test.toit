// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.
import cellular.modules.luat.air780e show Air780e
import cellular.modules.simcom.sim800l show Sim800l
import expect show *
import log
import net
import net.tcp

import .fake-modem

ADDRESS ::= net.SocketAddress (net.IpAddress.parse "10.0.0.1") 80

/**
Tests that the drivers recover when the network deactivates the PDP context.
*/
main:
  logger := log.default.with-level log.ERROR-LEVEL
  // The manual of the SIM800 uses both forms.
  ["+PDP: DEACT", "+PDP DEACT"].do: | message/string |
    test message: Air780e it logger --baud-rates=null
    test message: Sim800l it logger --baud-rates=null

test message/string [create]:
  // The IP states of the modem.
  state := "GPRSACT"
  has-coverage := true
  open-ids := {}
  modem/FakeModem? := null
  modem = FakeModem:: | command/string |
    if command == "AT+CIPSHUT":
      open-ids.clear
      state = "INITIAL"
      "SHUT OK"
    else if command == "AT+CIPMUX=1":
      state == "INITIAL" ? "OK" : "ERROR"
    else if command.starts-with "AT+CSTT=":
      if state == "INITIAL":
        state = "START"
        "OK"
      else: "ERROR"
    else if command == "AT+CIICR":
      if state == "START" and has-coverage:
        state = "GPRSACT"
        "OK"
      else: "ERROR"
    else if command.starts-with "AT+CIPSTART=":
      if state == "GPRSACT":
        id := int.parse command["AT+CIPSTART=".size .. command.index-of ","]
        open-ids.add id
        modem.send "$id, CONNECT OK" --delay=(Duration --ms=20)
        "OK"
      else: "ERROR"
    else if command.starts-with "AT+CIPCLOSE=":
      id := int.parse command["AT+CIPCLOSE=".size ..]
      if open-ids.contains id:
        open-ids.remove id
        "$id, CLOSE OK"
      else: "ERROR"
    else if command.starts-with "AT+CDNSGIP=":
      if state == "GPRSACT":
        modem.send "+CDNSGIP: 1,\"example.com\",\"10.0.0.2\"" --delay=(Duration --ms=20)
        "OK"
      else: "ERROR"
    else: "OK"

  driver := create.call modem
  try:
    network/net.Interface := driver.network-interface
    driver.configure "apn"
    lose := ::
      state = "DEACT"
      open-ids.clear
      modem.send message

    sockets := List 3: network.tcp-connect ADDRESS
    udp-socket := network.udp-open
    udp-socket.connect ADDRESS
    lose.call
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
    expect-equals 1 (modem.commands.filter: it == "AT+CIPSHUT").size
    sockets.do: | old/tcp.Socket | old.close
    udp-socket.close
    expect-equals 1 driver.sockets_.size
    expect-equals 1 open-ids.size
    second := with-timeout --ms=5_000: network.tcp-connect ADDRESS
    expect-equals 1 (modem.commands.filter: it == "AT+CIPSHUT").size
    second.close
    socket.close

    // DNS requests and UDP sockets restore the context, too.
    lose.call
    with-timeout --ms=3_000: while not driver.is-context-lost_: sleep --ms=10
    expect-equals "10.0.0.2" "$((with-timeout --ms=5_000: network.resolve "example.com").first)"
    lose.call
    with-timeout --ms=3_000: while not driver.is-context-lost_: sleep --ms=10
    udp-socket = with-timeout --ms=5_000: network.udp-open
    with-timeout --ms=5_000: udp-socket.connect ADDRESS
    udp-socket.close
    expect driver.sockets_.is-empty
  finally:
    driver.at-session_.close
    modem.close
