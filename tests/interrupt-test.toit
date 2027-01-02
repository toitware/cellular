// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import cellular.base.cellular show Cellular
import cellular.modules.luat.air780e show Air780e
import cellular.modules.quectel.bg96 show BG96
import cellular.modules.ublox.sara-r5 show SaraR5
import expect show *
import io
import log
import monitor
import net
import net.tcp
import net.udp

import .fake-modem

/**
Tests that operations on sockets can be interrupted by a timeout or a cancellation
  without a loss of data, of sockets, or of the connection to the modem.
*/

ADDRESS ::= net.SocketAddress (net.IpAddress.parse "10.0.0.1") 80

LOGGER ::= log.default.with-level log.ERROR-LEVEL

main:
  // The u-blox modems respond to the command itself with the address.
  [Bg96Modem, Air780eModem].do: | server/ModemServer |
    server.with-network: | network/net.Interface modem/FakeModem |
      test-lookup network server
      test-refused-lookup network server

  [Bg96Modem, Air780eModem, SaraR5Modem].do: | server/ModemServer |
    server.with-network: | network/net.Interface modem/FakeModem |
      test-tcp-read network server
      test-udp-receive network server
      test-receive-during-long-command network server
      test-tcp-write network server
      test-slow-uart network server
      test-close network server
      expect-not server.has-shut-down

/**
A modem with a UART that can be slow.
*/
class SlowModem extends FakeModem:
  slow-writer_/SlowWriter? := null

  constructor on-command/Lambda:
    super on-command
    slow-writer_ = SlowWriter writer_

  out -> io.Writer: return slow-writer_

  /** Sets the time the UART needs for each part of a command line. */
  write-delay= delay/Duration? -> none: slow-writer_.delay = delay

class SlowWriter extends io.Writer:
  writer_/io.Writer
  delay/Duration? := null

  constructor .writer_:

  try-write_ data/io.Data from/int to/int -> int:
    if delay: sleep delay
    return writer_.try-write data from to

/**
Simulates the socket commands of a modem.
*/
abstract class ModemServer:
  modem_/SlowModem? := null
  driver_/any := null
  open-ids/Set := {}
  // The data that the modem has received for the only open socket.
  received/Deque := Deque
  has-shut-down/bool := false
  /** Is called when the driver asks for received data. */
  on-receive-command/Lambda? := null
  is-refusing-lookups/bool := false

  /** Handles the $command. Returns null if the answer comes later. */
  abstract answer_ command/string -> string?
  abstract create-driver_ modem/FakeModem -> any
  /** Tells the driver the $address of the $host. */
  abstract notify-lookup_ host/string address/string -> none
  /** Tells the driver that there is data. */
  abstract notify_ id/int -> none

  on-command_ command/string -> string?:
    if command.contains "POWD" or command.contains "PWROFF": has-shut-down = true
    if command.contains "DNSGIP":
      if is-refusing-lookups: return "ERROR"
      host := (command.split "\"")[1]
      task --background::
        sleep --ms=100
        notify-lookup_ host (host == "first" ? "10.0.0.1" : "10.0.0.2")
      return "OK"
    is-receive := ["QIRD", "CIPRXGET=2", "USORF"].any: command.contains it
    if is-receive and on-receive-command: on-receive-command.call
    return answer_ command

  with-network [block]:
    modem_ = SlowModem:: on-command_ it
    driver := create-driver_ modem_
    driver_ = driver
    try:
      block.call driver.network-interface modem_
    finally:
      driver.at-session_.close
      modem_.close

  receive data/string -> none:
    received.add data
    notify_ open-ids.first

  /** Sends the $answer after the time a real modem may need for it. */
  answer-later answer/string -> string?:
    modem_.send answer --delay=(Duration --ms=30)
    return null

  /** Extracts the integer at the $index from the parameters of the $command. */
  static parameter command/string index/int -> int:
    return int.parse ((command[(command.index-of "=") + 1 ..]).split ",")[index]

class Bg96Modem extends ModemServer:
  create-driver_ modem/FakeModem -> any:
    return BG96 modem LOGGER --baud-rates=null --is-always-online

  notify-lookup_ host/string address/string -> none:
    modem_.send "+QIURC: \"dnsgip\",0,1,600"
    modem_.send "+QIURC: \"dnsgip\",\"$address\""

  notify_ id/int -> none:
    modem_.send "+QIURC: \"recv\",$id"

  answer_ command/string -> string?:
    if command.starts-with "AT+QIOPEN":
      id := ModemServer.parameter command 1
      if open-ids.contains id: return "ERROR"
      open-ids.add id
      return "OK\r\n\r\n+QIOPEN: $id,0"
    if command.starts-with "AT+QICLOSE":
      open-ids.remove (ModemServer.parameter command 0)
    if command.starts-with "AT+QISEND": return answer-later "SEND OK"
    if command.starts-with "AT+QIRD":
      if received.is-empty: return "+QIRD: 0\r\n\r\nOK"
      data/string := received.first
      received.remove-first
      is-udp := not command.contains ",1500"
      return answer-later "+QIRD: $data.size$(is-udp ? ",\"10.0.0.1\",80" : "")\r\n$data\r\n\r\nOK"
    return "OK"

class Air780eModem extends ModemServer:
  create-driver_ modem/FakeModem -> any:
    return Air780e modem LOGGER --baud-rates=null

  notify-lookup_ host/string address/string -> none:
    modem_.send "+CDNSGIP: 1,\"$host\",\"$address\""

  notify_ id/int -> none:
    modem_.send "+CIPRXGET: 1,$id"

  answer_ command/string -> string?:
    if command.starts-with "AT+CIPSTART":
      id := ModemServer.parameter command 0
      if open-ids.contains id: return "ERROR"
      open-ids.add id
      return "OK\r\n\r\n$id, CONNECT OK"
    if command.starts-with "AT+CIPCLOSE":
      open-ids.remove (ModemServer.parameter command 0)
    if command.starts-with "AT+CIPSEND": return answer-later "$(ModemServer.parameter command 0), SEND OK"
    if command.starts-with "AT+CIPRXGET=2":
      id := ModemServer.parameter command 1
      if received.is-empty: return "+CIPRXGET: 2,$id,0,0\r\n\r\nOK"
      data/string := received.first
      received.remove-first
      return answer-later "+CIPRXGET: 2,$id,$data.size,0\r\n$data\r\n\r\nOK"
    return "OK"

class SaraR5Modem extends ModemServer:
  create-driver_ modem/FakeModem -> any:
    return SaraR5 modem LOGGER --uart-baud-rates=[115_200] --is-always-online

  notify-lookup_ host/string address/string -> none:
    unreachable

  notify_ id/int -> none:
    modem_.send "+UUSORD: $id,1"
    modem_.send "+UUSORF: $id,1"

  answer_ command/string -> string?:
    if command.starts-with "AT+USOCR":
      id := 0
      while open-ids.contains id: id++
      open-ids.add id
      return "+USOCR: $id\r\n\r\nOK"
    if command.starts-with "AT+USOCL":
      open-ids.remove (ModemServer.parameter command 0)
    if command.starts-with "AT+USOCTL":
      return "+USOCTL: $(ModemServer.parameter command 0),11,0\r\n\r\nOK"
    if command.starts-with "AT+USOWR": return answer-later "OK"
    if command.starts-with "AT+USORD" or command.starts-with "AT+USORF":
      name := command["AT".size .. command.index-of "="]
      id := ModemServer.parameter command 0
      is-udp := name == "+USORF"
      if received.is-empty: return "$name: $id,$(is-udp ? "0" : "\"\"")\r\n\r\nOK"
      data/string := received.first
      if (ModemServer.parameter command 1) == 0: return "$name: $id,$data.size\r\n\r\nOK"
      received.remove-first
      return answer-later "$name: $id,$(is-udp ? "\"10.0.0.1\",80," : "")$data.size,\"$data\"\r\n\r\nOK"
    return "OK"

/**
Calls the $block, which returns received data or null, until all data is there.

Interrupts each call at another point in time.
*/
collect --count/int [block] -> string:
  result := ""
  ms := 0
  while result.size < count and ms < 400:
    ms += 7
    catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
      with-timeout --ms=(ms % 60):
        data/ByteArray? := block.call
        if data: result += data.to-string
  return result

test-tcp-read network/net.Interface server/ModemServer:
  socket := network.tcp-connect ADDRESS
  server.receive "abc"
  server.receive "def"
  server.receive "ghi"
  expect-equals "abcdefghi" (collect --count=9: socket.in.read)
  socket.close
  expect server.open-ids.is-empty

test-udp-receive network/net.Interface server/ModemServer:
  socket := network.udp-open
  socket.connect ADDRESS
  server.receive "abc"
  server.receive "def"
  server.receive "ghi"
  expect-equals "abcdefghi" (collect --count=9: socket.read)
  socket.close
  expect server.open-ids.is-empty

/** A receive doesn't wait for a long command of another task if it is interrupted. */
test-receive-during-long-command network/net.Interface server/ModemServer:
  socket := network.udp-open
  socket.connect ADDRESS
  server.receive "abc"
  is-done := monitor.Latch
  receiver := task::
    try:
      socket.read
    finally:
      critical-do: is-done.set true
  // Get in line for the modem when the receiver uses it for the first time. The u-blox
  // driver needs it several times for one datagram.
  is-released := monitor.Latch
  server.on-receive-command = ::
    server.on-receive-command = null
    task --background::
      server.driver_.at_.do: sleep --ms=2_000
      is-released.set true
  sleep --ms=200
  duration := Duration.of:
    receiver.cancel
    is-done.get
  expect duration < (Duration --s=1)
  is-released.get
  server.received.clear
  socket.close
  expect server.open-ids.is-empty

/** Tests that the result of an interrupted lookup isn't used for another host. */
test-lookup network/net.Interface server/ModemServer:
  for ms := 1; ms < 200; ms += 11:
    catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
      with-timeout --ms=ms:
        expect-equals "10.0.0.1" (network.resolve "first").first.stringify
    with-timeout --ms=2_000:
      expect-equals "10.0.0.2" (network.resolve "second").first.stringify

/** Tests that a lookup doesn't wait for the result of one that the modem refused. */
test-refused-lookup network/net.Interface server/ModemServer:
  server.is-refusing-lookups = true
  expect-throw "ERROR []": with-timeout --ms=2_000: network.resolve "first"
  server.is-refusing-lookups = false
  with-timeout --ms=2_000:
    expect-equals "10.0.0.2" (network.resolve "second").first.stringify

/** Interrupts writes at different points in time. */
test-tcp-write network/net.Interface server/ModemServer:
  socket := network.tcp-connect ADDRESS
  for ms := 1; ms < 160; ms += 9:
    catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
      with-timeout --ms=ms: socket.out.write "data"
  // The other sockets and new ones must still work.
  (network.tcp-connect ADDRESS).close
  socket.close
  expect server.open-ids.is-empty

/** Interrupts a command while the driver still writes the command line. */
test-slow-uart network/net.Interface server/ModemServer:
  socket := network.tcp-connect ADDRESS
  server.modem_.write-delay = Duration --ms=10
  server.receive "abc"
  exception := catch: with-timeout --ms=35: socket.in.read
  if exception: expect-equals DEADLINE-EXCEEDED-ERROR exception
  server.modem_.write-delay = null
  // The other sockets and new ones must still work.
  (network.tcp-connect ADDRESS).close
  socket.close
  expect server.open-ids.is-empty

/** Closes sockets in a task that is canceled. */
test-close network/net.Interface server/ModemServer:
  [
    :: network.tcp-connect ADDRESS,
    :: (network as any).udp-open,
  ].do: | open/Lambda |
    socket := open.call
    if socket is udp.Socket: socket.connect ADDRESS
    done := monitor.Latch
    started := monitor.Latch
    closer := task::
      try:
        started.set true
        sleep (Duration --s=10)
      finally:
        socket.close
        critical-do: done.set true
    started.get
    closer.cancel
    with-timeout --ms=5_000: done.get
    expect server.open-ids.is-empty
