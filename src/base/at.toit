// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import io
import log

CLOSED-ERROR_ ::= "AT_SESSION_CLOSED"
COMMAND-TIMEOUT-ERROR ::= "AT_COMMAND_TIMEOUT"

/**
Command to be send on a AT $Session. The command must be one of the 4 types
  `action`, `read`, `test` or `set`.
*/
class Command:
  static DEFAULT-TIMEOUT ::= Duration --s=2

  static ACTION_ ::= ""
  static READ_ ::= "?"
  static SET_ ::= "="
  static TEST_ ::= "=?"
  static RAW_ ::= "R"

  static COMMA_ ::= #[',']
  static DOUBLE-QUOTE_ ::= #['"']

  name/string
  type/string
  parameters/List ::= []
  data ::= null

  timeout/Duration

  constructor.action .name --.timeout=DEFAULT-TIMEOUT:
    type = ACTION_

  constructor.read .name  --.timeout=DEFAULT-TIMEOUT:
    type = READ_

  constructor.test .name  --.timeout=DEFAULT-TIMEOUT:
    type = TEST_

  constructor.set .name --.parameters=[] --.data=null --.timeout=DEFAULT-TIMEOUT:
    type = SET_

  constructor.raw command/string --s3-data/bool=true --.timeout=DEFAULT-TIMEOUT:
    name = command
    type = RAW_
    data = s3-data

  write-parameters buffer/io.Writer:
    first := true
    parameters.do:
      if first: first = false
      else: buffer.write COMMA_
      if it == null:
        // Don't write anything for nulls.
      else if it is string:
        buffer.write DOUBLE-QUOTE_
        buffer.write it
        buffer.write DOUBLE-QUOTE_
      else:
        buffer.write it.stringify

  stringify -> string:
    if type == RAW_: return "raw[$name]$(data ? "+s3" : "")"
    buffer := io.Buffer
    write-parameters buffer
    return "AT$name$type$buffer.bytes.to-string-non-throwing"

/**
Returns the parsed parts that make up the $line.

If $plain is set, the parser will not attempt to parse integers but instead
  return them as unparsed strings.
*/
parse-response line/ByteArray --plain=false -> List:
  parts := List
  index := 0
  size := line.size
  // Truncate tailing spaces.
  while size > 0 and line[size - 1] == ' ': size--
  while index < size:
    // Trim spaces.
    while index < size and line[index] == ' ': index++
    if index >= size: break
    end := index-of-unquoted_ line ',' --from=index --to=size
    if end <= index:
      parts.add null
    else if line[index] == '"':
      // The closing quote is missing if the line was cut off.
      is-terminated := end > index + 1 and line[end - 1] == '"'
      parts.add
        line.to-string-non-throwing index + 1 (is-terminated ? end - 1 : end)
    else if plain:
      parts.add
        line.to-string-non-throwing index end
    else if line[index] == '(':
      end = index-of-unquoted_ line ')' --from=index --to=size
      parts.add
        parse-response line[index + 1..end]
      // Monarch has a non-comma-separated tuple list.
      if end + 1 < size and line[end + 1] == ',':
        // Advance $end to the ','.
        end++
    else:
      if (line.index-of '.' --from=index --to=end) >= 0:
        // Not everything with a '.' is a number. It could be an IP address.
        str := line.to-string-non-throwing index end
        f := float.parse str --if-error=: null
        parts.add
          f ? f : str
      else:
        i := int.parse line[index..end] --radix=10 --if-error=: null
        parts.add
          i ? i : line.to-string-non-throwing index end

    index = end + 1
  return parts

/**
Finds the first $char that isn't inside a quoted string.

Returns $to if there is none.
*/
index-of-unquoted_ line/ByteArray char/int --from/int --to/int -> int:
  is-quoted := false
  for i := from; i < to; i++:
    c := line[i]
    if c == '"': is-quoted = not is-quoted
    else if c == char and not is-quoted: return i
  return to

/**
An AT session from a reader and a writer. The session can send AT commands to the
  while also processing URCs received.
*/
class Session:
  static DEFAULT-COMMAND-DELAY ::= Duration --ms=100

  static CR ::= 13

  static EOF ::= "UNEXPECTED_END_OF_READER"

  s3/int
  data-marker/int
  command-delay/Duration
  data-delay/Duration?

  reader_/io.Reader
  writer_/io.Writer
  logger_/log.Logger

  processor_/Processer_ ::= Processer_
  urc-handlers_/Map ::= {:}
  never-responses_/Set ::= {}  // The names of URCs that are never responses to a command.
  response-parsers_/Map ::= {:}
  ok-termination_/List ::= ["OK".to-byte-array]
  error-termination_/List ::= ["ERROR".to-byte-array]
  on-unhandled-line_/Lambda? := null

  s3-data_/ByteArray

  command_/Command? := null
  command-deadline_/int := 0
  can-write-at_/int := 0
  responses_/List := []

  task_ := null
  error_/string? := null

  constructor .reader_ .writer_
      --logger
      --.s3=CR
      --.data-marker='@'
      --.command-delay=DEFAULT-COMMAND-DELAY
      --.data-delay=null:
    s3-data_ = #[CR]
    logger_ = logger

    task_ = task::
      error := catch --trace=(: it != EOF):
        run_
      abort_ (error or CLOSED-ERROR_)

  /**
  Closes the AT session. This will abort any ongoing command.
  */
  close:
    abort_ CLOSED-ERROR_
    task_.cancel

  /**
  Returns true if the session is closed.
  */
  is-closed -> bool: return error_ != null

  /**
  Adds an OK termination condition.

  The string `OK` is present by default.
  */
  add-ok-termination termination/string:
    ok-termination_.add termination.to-byte-array

  /**
  Adds an ERROR termination condition.

  The string `ERROR` is present by default.
  */
  add-error-termination termination/string:
    error-termination_.add termination.to-byte-array

  /**
  Adds a custom response parser for the given $command name.

  The lambda is called with one argument, an $io.Reader.
  */
  add-response-parser command/string lambda/Lambda:
    response-parsers_.update command --if-absent=(: lambda): throw "parser already registered: $command"

  /**
  Register a URC (Unsolicited Result Code) handler for the command $name.

  A line with this name that arrives while a command with the same name is active
    is taken for a response to that command. Some commands never have such a
    response, although there is a URC with their name. For example, the result of
    a "+QIOPEN" arrives after the command is done, and possibly while another
    "+QIOPEN" is active. Set $is-never-response for them, so that all these lines
    are given to the $lambda.
  */
  register-urc name/string --is-never-response/bool=false lambda/Lambda:
    urc-handlers_.update name --if-absent=(: lambda): throw "urc already registered: $name"
    if is-never-response: never-responses_.add name

  /**
  Unregister an already registered URC handler for the command $name.
  */
  unregister-urc name/string:
    urc-handlers_.remove name
      --if-absent=: throw "urc not registered: $name"
    never-responses_.remove name

  /**
  Sets a callback for non-URC plain lines.

  Some modules send asynchronous responses that are not URCs (no "+" prefix).
    For example, the SIM800L sends "<id>, CONNECT OK" after CIPSTART. These
    lines can arrive at any time, including during other active commands.

  The callback receives the line as a string and must return true if it
    handled the line. When no command is active, unhandled lines are
    silently discarded. When a command is active, unhandled lines are
    added as plain-text responses.
  */
  on-unhandled-line= callback/Lambda?:
    on-unhandled-line_ = callback

  /**
  Executes a `read` command with the $command-name.
  */
  read command-name/string --timeout/Duration?=null -> Result:
    return send
      Command.read command-name --timeout=timeout

  /**
  Executes a $Command.read with the $command-name.

  Returns null on time out when non $check.
  */
  read command-name/string --timeout/Duration?=null --check -> Result?:
    cmd ::= Command.read command-name --timeout=timeout
    return check ? send cmd : send-non-check cmd

  /**
  Executes a `test` command with the $command-name.
  */
  test command-name/string --timeout/Duration?=null -> Result:
    return send
      Command.test command-name --timeout=timeout

  /**
  Executes a $Command.test with the $command-name.

  Returns null on time out when non $check.
  */
  test command-name/string --timeout/Duration?=null --check -> Result?:
    cmd ::= Command.test command-name --timeout=timeout
    return check ? send cmd : send-non-check cmd

  /**
  Executes a `set` command with the $command-name, along with $parameters and optional $data.
  */
  set command-name/string parameters/List --data=null --timeout/Duration?=null -> Result:
    return send
      Command.set command-name --parameters=parameters --data=data --timeout=timeout

  /**
  Executes a $Command.set with the $command-name.

  Returns null on time out when non $check.
  */
  set command-name/string parameters/List --data=null --timeout/Duration?=null --check/bool-> Result?:
    cmd ::= Command.set command-name --parameters=parameters --data=data --timeout=timeout
    return check ? send cmd : send-non-check cmd

  /**
  Executes an `action` command with the $command-name.
  */
  action command-name/string --timeout/Duration?=null -> Result:
    return send
      Command.action command-name --timeout=timeout

  /**
  Executes a $Command.action with the $command-name.

  Returns null on time out when non $check.
  */
  action command-name/string --timeout/Duration?=null --check/bool -> Result?:
    cmd ::= Command.action command-name --timeout=timeout
    return check ? send cmd : send-non-check cmd

  /**
  Executes the $command on the Session. If the $send call is aborted (e.g. timeout), the Session
    will delay the next action until a response is received or the $Command.timeout is expired.

  If $atomic is true, then the call can't be interrupted by a cancellation or a
    $with-timeout of the caller once the command is sent. It still ends after the
    $Command.timeout. This is necessary for commands whose response is lost for
    good if nobody waits for it, like the ones that take received data out of the
    modem.

  Only one command can be executed at the time. Use the $Locker in a multi-task environment.
  */
  send command/Command --atomic/bool=false -> Result:
    return send_ command
      --atomic=atomic
      --on-timeout=: throw COMMAND-TIMEOUT-ERROR
      --on-error=: | exception result | throw (exception ? exception : "$result")

  /**
  The same as $send, but returns null when it times out.
  */
  send-non-check command/Command -> Result?:
    return send_ command --on-timeout=(: return null) --on-error=(: return null)

  send_ command/Command --atomic/bool=false [--on-timeout] [--on-error] -> Result:
    while true:
      if error_: throw error_

      now := Time.monotonic-us
      ready-at := max can-write-at_ command-deadline_

      if ready-at <= now: break

      // Add one to avoid rounding down to a number of milliseconds that
      // will not get us past 'ready at'.
      duration-ms := min 250 ((ready-at - now) / 1000) + 1
      sleep --ms=duration-ms

    now := Time.monotonic-us
    if command-deadline_ > now: throw "COMMAND ALREADY IN PROGRESS"

    command_ = command
    command-deadline_ = now + command.timeout.in-us
    responses_ = []

    // Don't let the caller's deadline or a cancellation cut off the command. It
    // would abort the session, and with it all connections of the modem.
    critical-do --no-respect-deadline:
      Task_.current.with-deadline_ command-deadline_:
        try:
          write-command_ command
        finally: | is-exception exception |
          // Abort stream if write failed (especially timeout), as this will leave
          // the session in an undefined state.
          if is-exception: abort_ exception.value

    if result := wait-for-result_ --atomic=atomic:
      if not is-ok-termination_ result.code.to-byte-array:
        exception := result.exception
        on-error.call exception result
      return result

    return on-timeout.call

  wait-for-result_ --atomic/bool -> Result?:
    if not atomic: return processor_.wait-for-result command-deadline_
    critical-do --no-respect-deadline: return processor_.wait-for-result command-deadline_
    unreachable

  abort_ error:
    if not error_:
      error_ = error
      processor_.close error
      command-deadline_ = 0
      task_.cancel

  write-command_ command/Command:
    logger_.with-level log.DEBUG-LEVEL: it.debug "-> $command"
    if command.type == Command.RAW_:
      writer_.write command.name
      if command.data: writer_.write s3-data_
    else:
      writer_.write "AT"
      writer_.write command.name
      writer_.write command.type
      command.write-parameters writer_
      writer_.write s3-data_

  dispatch-urc_ urc/string response/List:
    delay-next-request_
    urc-handlers_.do: | prefix lambda |
      if urc.starts-with prefix:
        logger_.with-level log.DEBUG-LEVEL: it.debug "<- [URC] $urc $response"
        lambda.call response
        return
    logger_.with-level log.DEBUG-LEVEL: it.debug "<- *ignored* [URC] $urc $response"

  /**
  Checks whether the $line is a termination string.

  Also handles prefixed terminations like "<id>, SEND OK" used by some
    modules (e.g. SIM800L in multi-connection mode).
  */
  is-terminating_ line/ByteArray:
    return is-ok-termination_ line or is-error-termination_ line

  is-ok-termination_ line/ByteArray -> bool:
    if ok-termination_.contains line: return true
    return is-prefixed-termination_ line ok-termination_

  is-error-termination_ line/ByteArray -> bool:
    if error-termination_.contains line: return true
    return is-prefixed-termination_ line error-termination_

  static is-prefixed-termination_ line/ByteArray terminations/List -> bool:
    str := line.to-string-non-throwing
    comma := str.index-of ", "
    if comma >= 0:
      suffix := (str.copy comma + 2).to-byte-array
      return terminations.contains suffix
    return false

  is-echo_ line/ByteArray:
    return line.size >= 3 and line[0] == 'A' and line[1] == 'T' and line[2] == '+'

  run_:
    while true:
      c := reader_.peek-byte 0
      if c == '+':
        read-formatted_
      else if c == data-marker:
        reader_.skip 1
        if command := command_:
          if data := command.data:
            // Wait before sending data.
            if data-delay: sleep data-delay
            writer_.write data
            logger_.with-level log.DEBUG-LEVEL: it.debug "<- $(%c data-marker)"
            logger_.with-level log.DEBUG-LEVEL: it.debug "-> <$(data.size) bytes>"
            continue
        logger_.with-level log.DEBUG-LEVEL: it.debug "<- $(%c data-marker) *no data*"
      else if c >= 32:
        if not command_:
          line := reader_.read-bytes-up-to s3
          str := line.to-string-non-throwing
          handled := on-unhandled-line_ and (on-unhandled-line_.call str)
          if handled:
            logger_.with-level log.DEBUG-LEVEL: it.debug "<- $str (unhandled)"
          // Discard unhandled lines when no command is active.
        else:
          read-plain_
      else:
        reader_.skip 1

  read-formatted_:
    // Formatted output: `+CMD: ...\r`.
    // Find end of line. Note it may not be valid for custom parsers.
    line-end := reader_.index-of s3
    // Look for ':'.
    cmd-end := reader_.index-of ':' --to=line-end
    if cmd-end < 0:
      // If we didn't find a ':' within the line, it's an URC with no param.
      cmd := (reader_.read-bytes line-end).to-string-non-throwing
      dispatch-urc_ cmd []
      return

    cmd-bytes := reader_.peek-bytes cmd-end
    if is-terminating_ cmd-bytes:
      line := (reader_.read-bytes line-end).to-string-non-throwing
      reader_.skip 1  // Skip s3.
      logger_.with-level log.DEBUG-LEVEL: it.debug "<- $line"
      complete-command_ line
      return

    cmd := cmd-bytes.to-string-non-throwing
    cmd-end++
    if (reader_.peek-byte cmd-end) == ' ': cmd-end++
    reader_.skip cmd-end

    parsed := response-parsers_.get cmd
      --if-present=:
        logger_.with-level log.DEBUG-LEVEL: it.debug "<- $cmd: <custom>"
        it.call reader_
      --if-absent=:
        bytes := reader_.read-bytes line-end - cmd-end
        reader_.skip 1  // Skip s3.
        logger_.with-level log.DEBUG-LEVEL: it.debug "<- $cmd: $bytes.to-string-non-throwing"
        parse-response bytes

    if command_ and command_.name == cmd and not never-responses_.contains cmd:
      responses_.add parsed
    else:
      dispatch-urc_ cmd parsed

  read-plain_:
    line := reader_.read-bytes-up-to s3
    if line.size == 0: return
    logger_.with-level log.DEBUG-LEVEL: it.debug "<- $line.to-string-non-throwing"
    if is-echo_ line: return
    if is-terminating_ line:
      complete-command_ line.to-string-non-throwing
      return

    // Check if the callback handles this line (e.g., stray
    // "<n>, CONNECT OK" that arrived during another command).
    str := line.to-string-non-throwing
    handled := on-unhandled-line_ and (on-unhandled-line_.call str)
    if handled:
      logger_.with-level log.DEBUG-LEVEL: it.debug "  (dispatched via callback)"
      return

    if command_:
      responses_.add
        parse-response line --plain=true

  complete-command_ code:
    delay-next-request_
    command-deadline_ = 0
    if command_:
      command_ = null
      processor_.set-result
        Result code responses_

  delay-next-request_:
    // Delay the next write after a response or an URC.
    can-write-at_ = Time.monotonic-us + command-delay.in-us

monitor Processer_:
  result_/Result? := null

  set-result result/Result:
    result_ = result

  wait-for-result deadline/int -> Result?:
    result_ = null
    has-result := try-await --deadline=deadline: result_
    if not has-result: return null
    r := result_
    result_ = null
    return r

  close error:
    result_ = Result.exception error

/**
Result from executing an AT $Command on a $Session.
*/
class Result:
  static COMMAND-ERROR-CODE_ ::= "COMMAND ERROR"

  code/string
  responses/List

  constructor .code .responses:

  constructor.exception exception/any:
    code = COMMAND-ERROR-CODE_
    responses = [ exception ]

  exception:
    if code != COMMAND-ERROR-CODE_ or responses.size != 1: return null
    return responses[0]

  single -> List:
    if responses.size != 1: throw "FORMAT_ERROR: $responses"
    return responses[0]

  last -> List:
    if responses.size < 1: throw "FORMAT_ERROR: $responses"
    return responses[responses.size - 1]

  stringify -> string:
    return "$code $responses"

monitor Locker:
  session_/Session
  constructor .session_:

  do [block] -> any:
    return block.call session_
