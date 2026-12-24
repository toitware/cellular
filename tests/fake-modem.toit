// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import io
import monitor
import uart

/**
A modem that answers AT commands without any hardware.

Pass it as UART port to a driver.
*/
class FakeModem extends uart.HostPort:
  reader_/ChannelReader_ ::= ChannelReader_
  writer_/CommandWriter_
  commands/List ::= []

  /**
  Calls the $on-command lambda with each command line, without the
    terminating '\r'. The lambda must return the answer, or null if the modem
    should not answer.
  */
  constructor on-command/Lambda:
    writer_ = CommandWriter_
    // We don't use the pseudo-terminal, but the port needs a real device.
    super "/dev/ptmx" --baud-rate=115200
    writer_.on-line_ = :: | line/string |
      commands.add line
      answer := on-command.call line
      if answer: send answer

  in -> io.Reader: return reader_
  out -> io.Writer: return writer_

  baud-rate= rate/int -> none:

  /**
  Sends the $line to the driver.

  If a $delay is given, sends the line from another task after that time.
  */
  send line/string --delay/Duration -> none:
    task --background::
      sleep delay
      send line

  send line/string -> none:
    send-raw "\r\n$line\r\n".to-byte-array

  send-raw data/ByteArray -> none:
    reader_.channel_.send data

class ChannelReader_ extends io.Reader:
  channel_/monitor.Channel ::= monitor.Channel 100

  read_ -> ByteArray?:
    return channel_.receive

class CommandWriter_ extends io.Writer:
  on-line_/Lambda? := null
  buffer_/string := ""

  try-write_ data/io.Data from/int to/int -> int:
    bytes := ByteArray (to - from)
    data.write-to-byte-array bytes --at=0 from to
    buffer_ += bytes.to-string
    while true:
      index := buffer_.index-of "\r"
      if index < 0: break
      line := buffer_[..index]
      buffer_ = buffer_[index + 1..]
      on-line_.call line
    return to - from
