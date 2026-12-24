// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.
import cellular.modules.luat.air780e show Air780e
import expect show *
import log
import net
import net.udp

import .fake-modem

ADDRESS ::= net.SocketAddress (net.IpAddress.parse "10.0.0.1") 80

main:
  test-refused-connects "CONNECT FAIL"
  test-refused-connects "CLOSED"
  test-connect-timeout
  test-udp-connect

with-network on-command/Lambda [block]:
  modem := FakeModem on-command
  driver := Air780e modem (log.default.with-level log.INFO-LEVEL) --baud-rates=null
  try:
    block.call driver.network-interface modem
  finally:
    driver.at-session_.close
    modem.close

/** Extracts the ID of the connection from a CIPSTART command. */
connection-id command/string -> int:
  return int.parse command["AT+CIPSTART=".size .. (command.index-of ",")]

test-refused-connects result/string:
  answer := result
  modem/FakeModem? := null
  on-command := :: | command/string |
    if command.starts-with "AT+CIPSTART":
      modem.send "$(connection-id command), $answer" --delay=(Duration --ms=20)
    "OK"
  with-network on-command: | network/net.Interface fake/FakeModem |
    modem = fake
    // The modem has six connections.
    10.repeat:
      expect-throw "CONNECT_FAILED": with-timeout --ms=5_000: network.tcp-connect ADDRESS
    answer = "CONNECT OK"
    socket := network.tcp-connect ADDRESS
    socket.close

test-connect-timeout:
  with-network (:: "OK"): | network/net.Interface modem/FakeModem |
    10.repeat:
      expect-throw DEADLINE-EXCEEDED-ERROR:
        with-timeout --ms=50: network.tcp-connect ADDRESS
    expect-equals 10
        (modem.commands.filter: it.starts-with "AT+CIPCLOSE").size

test-udp-connect:
  answer := "CONNECT FAIL"
  modem/FakeModem? := null
  on-command := :: | command/string |
    if command.starts-with "AT+CIPSTART":
      modem.send "$(connection-id command), $answer" --delay=(Duration --ms=20)
    "OK"
  with-network on-command: | network/net.Interface fake/FakeModem |
    modem = fake
    socket := network.udp-open
    expect-throw "CONNECT_FAILED": with-timeout --ms=5_000: socket.connect ADDRESS
    socket.close
    answer = "CONNECT OK"
    socket = network.udp-open
    with-timeout --ms=5_000: socket.connect ADDRESS
    socket.close
