// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import cellular.modules.quectel.bg96 show BG96
import expect show *
import log
import net
import net.tcp

import .fake-modem

ADDRESS ::= net.SocketAddress (net.IpAddress.parse "10.0.0.1") 80

main:
  test-refused-connects --delay=(Duration --ms=20)
  // The result can also arrive together with the 'OK'.
  test-refused-connects --delay=Duration.ZERO
  test-connect-timeout

with-network on-command/Lambda [block]:
  modem := FakeModem on-command
  driver := BG96 modem (log.default.with-level log.INFO-LEVEL) --baud-rates=null --is-always-online
  try:
    block.call driver.network-interface modem
  finally:
    driver.at-session_.close
    modem.close

/** Extracts the ID of the socket from an open or close command. */
socket-id command/string -> int:
  parts := (command[(command.index-of "=") + 1..]).split ","
  return int.parse parts[(command.starts-with "AT+QIOPEN") ? 1 : 0]

test-refused-connects --delay/Duration:
  is-refusing := true
  open-ids := {}
  modem/FakeModem? := null
  on-command := :: | command/string |
    if command.starts-with "AT+QIOPEN":
      id := socket-id command
      if open-ids.contains id: "ERROR"
      else:
        open-ids.add id
        result := "+QIOPEN: $id,$(is-refusing ? 566 : 0)"
        if delay == Duration.ZERO: "OK\r\n\r\n$result"
        else:
          modem.send result --delay=delay
          "OK"
    else:
      if command.starts-with "AT+QICLOSE": open-ids.remove (socket-id command)
      "OK"
  with-network on-command: | network/net.Interface fake/FakeModem |
    modem = fake
    // The modem has twelve sockets.
    20.repeat:
      expect-throw "CONNECT_FAILED: 566": with-timeout --ms=5_000: network.tcp-connect ADDRESS
    is-refusing = false
    socket := network.tcp-connect ADDRESS
    socket.close
    expect open-ids.is-empty

test-connect-timeout:
  opened := null
  with-network (:: | command/string |
      if command.starts-with "AT+QIOPEN": opened = socket-id command
      "OK"): | network/net.Interface modem/FakeModem |
    expect-throw DEADLINE-EXCEEDED-ERROR:
      with-timeout --ms=200: network.tcp-connect ADDRESS
    // The connection is established too late.
    modem.send "+QIOPEN: $opened,0"
    sleep --ms=3_000

    task::
      sleep --ms=200
      modem.send "+QIOPEN: $opened,0"
    socket := network.tcp-connect ADDRESS
    socket.close
