// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import cellular.modules.quectel.bg96 show BG96
import cellular.modules.sequans.monarch show Monarch
import expect show *
import log
import monitor
import net
import net.tcp
import net.udp

import .fake-modem

/**
Tests that several tasks can open sockets at the same time.
*/

ADDRESS ::= net.SocketAddress (net.IpAddress.parse "10.0.0.1") 80
LOGGER ::= log.default.with-level log.INFO-LEVEL

main:
  test-quectel
  test-quectel-result-during-open
  test-sequans
  test-sequans-refused-connects
  test-sequans-remote-close-during-close

/** Extracts the parameter with the given $index from the $command. */
parameter command/string index/int -> int:
  return int.parse (command[(command.index-of "=") + 1..].split ",")[index]

test-quectel:
  open-ids := {}
  modem/FakeModem? := null
  modem = FakeModem:: | command/string |
    if command.starts-with "AT+QIOPEN":
      id := parameter command 1
      if open-ids.contains id: "ERROR"
      else:
        open-ids.add id
        modem.send "+QIOPEN: $id,0" --delay=(Duration --ms=20)
        "OK"
    else:
      if command.starts-with "AT+QICLOSE": open-ids.remove (parameter command 0)
      "OK"
  driver := BG96 modem LOGGER --baud-rates=null --is-always-online
  network := driver.network-interface
  open-and-close [
    :: network.udp-open,
    :: network.tcp-connect ADDRESS,
    :: network.udp-open,
  ]
  expect open-ids.is-empty
  driver.at-session_.close
  modem.close

test-sequans:
  open-ids := {}
  modem := FakeModem:: | command/string |
    if command.starts-with "AT+SQNSD=":
      id := parameter command 0
      if open-ids.contains id: "ERROR"
      else:
        open-ids.add id
        "OK"
    else:
      if command.starts-with "AT+SQNSH=": open-ids.remove (parameter command 0)
      "OK"
  driver := Monarch modem LOGGER --uart-baud-rates=[]
  network := driver.network-interface
  open-and-close (List 3:: network.tcp-connect ADDRESS)
  expect open-ids.is-empty
  driver.at-session_.close
  modem.close

test-sequans-refused-connects:
  is-refusing := true
  modem := FakeModem:: | command/string |
    // The modem also refuses to close a socket that isn't open.
    is-refusing and command.starts-with "AT+SQNS" and not command.starts-with "AT+SQNSCFG"
        ? "NO CARRIER"
        : "OK"
  driver := Monarch modem LOGGER --uart-baud-rates=[]
  network := driver.network-interface
  // The modem has six sockets.
  10.repeat:
    expect-not-null (catch: network.tcp-connect ADDRESS)
  is-refusing = false
  socket := network.tcp-connect ADDRESS
  socket.close
  driver.at-session_.close
  modem.close

/** The result of the first connection arrives while the modem handles the second command. */
test-quectel-result-during-open:
  modem := FakeModem:: | command/string |
    if not command.starts-with "AT+QIOPEN": "OK"
    else if (parameter command 1) == 0: "OK"
    else: "+QIOPEN: 0,0\r\n\r\nOK\r\n\r\n+QIOPEN: 1,0"
  driver := BG96 modem LOGGER --baud-rates=null --is-always-online
  network := driver.network-interface
  open-and-close (List 2:: network.tcp-connect ADDRESS)
  driver.at-session_.close
  modem.close

/** The peer closes a connection while the driver closes another one. */
test-sequans-remote-close-during-close:
  modem := FakeModem:: | command/string |
    command == "AT+SQNSH=1" ? "+SQNSH: 2\r\n\r\nOK" : "OK"
  driver := Monarch modem LOGGER --uart-baud-rates=[]
  network := driver.network-interface
  socket1 := network.tcp-connect ADDRESS
  socket2 := network.tcp-connect ADDRESS
  socket1.close
  with-timeout --ms=3_000: expect-null socket2.in.read
  socket2.close
  driver.at-session_.close
  modem.close

/** Calls all $openers at the same time, and then closes their sockets. */
open-and-close openers/List -> none:
  sockets := []
  errors := []
  done := monitor.Semaphore
  openers.do: | opener/Lambda |
    task::
      error := catch: sockets.add opener.call
      if error: errors.add error
      done.up
  with-timeout --ms=10_000: openers.size.repeat: done.down
  expect-list-equals [] errors
  sockets.do: it.close
