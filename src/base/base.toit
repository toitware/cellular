// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import log
import uart
import net
import net.tcp
import monitor

import .at as at
import .cellular
import ..state show SignalQuality

REGISTRATION-DENIED-ERROR ::= "registration denied"

/**
Calls the $block, which connects the $socket.

Closes the $socket if the $block doesn't complete. Otherwise, neither the
  driver nor the modem would release the socket, since the caller never gets to
  see it. Modems only have a few sockets.
*/
connect-or-close socket/tcp.Socket [block] -> none:
  is-connected := false
  try:
    block.call
    is-connected = true
  finally:
    if not is-connected:
      critical-do --no-respect-deadline: catch: socket.close

/**
Base functionality of Cellular modems, encapsulating the generic functionality.

Major things that are not implemented in the base is:
  * Chip configurations, e.g. bands and RATs.
  * TCP/UDP/IP stack.
*/
abstract class CellularBase implements Cellular:
  /** The time a modem needs at most to look up the address of a host. */
  static LOOKUP-TIMEOUT_ ::= Duration --s=60

  sockets_/Map ::= {:}
  logger/log.Logger
  at-session_/at.Session
  at_/at.Locker

  uart_/uart.Port
  uart-baud-rates/List

  cid_ := 1

  failed-to-connect/bool := false

  constants/Constants

  use-psm/bool := true

  is-lte-connection_ := false

  /**
  The number of consecutive pings without answer, after which the modem is
    considered dead. Each of them takes at least two seconds.
  */
  static MAX-UNANSWERED-PINGS_ ::= 10
  unanswered-pings_/int := 0

  /** The latch for the lookup that hasn't received a result yet, if any. */
  lookup-result_/monitor.Latch? := null
  /** The time until which a result for $lookup-result_ can arrive. */
  lookup-deadline_/int := 0

  constructor
      .uart_
      .at-session_
      --.logger
      --.uart-baud-rates
      --.constants
      --.use-psm:
    at_ = at.Locker at-session_

  abstract iccid -> string

  abstract configure apn/string --bands/List?=null --rats=null

  abstract close -> none

  close-uart -> none:
    uart_.close

  support-gsm_ -> bool:
    return false

  model:
    r := at_.do: it.action "+CGMM"
    return r.last.first

  version:
    r := at_.do: it.action "+CGMR"
    return r.last.first

  scan-for-operators -> List:
    operators := []
    at_.do: | session/at.Session |
      result := send-abortable_ session COPS.scan
      operators = result.last

    result := []
    operators.do: | o |
      if o is List and o.size == 5 and o[1] is string and o[0] != 3:  // 3 = operator forbidden.
        rat := o[4] is int ? o[4] : null
        result.add
          Operator o[3] --rat=rat
    return result

  connect-psm -> none:
    at_.do: | session/at.Session |
      connect_ session --operator=null --psm

  connect --operator/Operator?=null -> none:
    at_.do: | session/at.Session |
      connect_ session --operator=operator --no-psm

  // TODO(Lau): Support the other operator formats than numeric.
  get-connected-operator -> Operator?:
    catch --trace:
      at_.do: | session/at.Session |
        res := (send-abortable_ session COPS.read).last
        if res.size == 4 and res[1] == COPS.FORMAT-NUMERIC and res[2] is string and res[2].size == 5:
          return Operator res[2]
    return null

  detach:
    at_.do: | session/at.Session |
      send-abortable_ session COPS.deregister

  signal-strength -> float?:
    quality := signal-quality
    return quality ? quality.power : null

  signal-quality -> SignalQuality?:
    e := catch:
      res := at_.do: it.action "+CSQ"
      values := res.single
      power := values[0]
      power = (power == 99) ? null : power / 31.0
      quality := values[1]
      quality = (quality == 99) ? null : quality / 7.0
      return SignalQuality --power=power --quality=quality
    logger.warn "failed to read signal strength" --tags={"error": "$e"}
    return null

  wait-for-ready:
    at_.do: wait-for-ready_ it

  enable-radio:
    at_.do: | session/at.Session |
      session.send CFUN.online

  disable-radio -> none:
    at_.do: | session/at.Session |
      disable-radio_ session

  disable-radio_ session/at.Session:
    session.send CFUN.offline

  is-radio-enabled_ session/at.Session:
    result := session.send CFUN.get
    return result.single.first == "1"

  get-apn_ session/at.Session:
    ctx := session.read "+CGDCONT"
    ctx.responses.do:
      if it.first == cid_: return it[2]
    return ""

  set-apn_ session/at.Session apn:
    session.set "+CGDCONT" [cid_, "IP", apn]

  wait-for-ready_ session/at.Session:
    while true:
      // We try to power on the modem a number of
      // times (until we run out of time) to improve
      // the robustness of the power on sequence.
      power-on
      if select-baud_ session: break

  enter-configuration-mode_ session/at.Session:
    disable-radio_ session
    wait-for-sim_ session

  select-baud_ session/at.Session --count=5:
    preferred := uart-baud-rates.first
    count.repeat:
      uart-baud-rates.do: | rate |
        uart_.baud-rate = rate
        if is-ready_ session:
          // If the current rate isn't the preferred one, we assume
          // we can change it to the preferred one. If it already is
          // the preferred one, it is enough for us to know that we
          // can talk to the modem using the rate, so we conclude
          // that we correctly configured the rate.
          if rate != preferred:
            set-baud-rate_ session preferred
          return true
    return false

  is-ready_ session/at.Session:
    response := session.action "" --timeout=(Duration --ms=250) --no-check

    if response == null:
      // By sleeping for even a little while here, we get a check for whether or
      // not we're past any deadline set by the caller of this method. The sleep
      // inside the is_ready call isn't enough, because it is wrapped in a catch
      // block. If we're out of time, we will throw a DEADLINE_EXCEEDED exception.
      sleep --ms=10
      return false

    // Wait for data to be flushed.
    sleep --ms=100

    // Disable echo.
    session.action "E0"
    // Verbose errors.
    session.set "+CMEE" [2]
    // TODO(anders): This is where we want to use an optional PIN:
    //   session.set "+CPIN" ["1234"]

    return true

  wait-for-sim_ session/at.Session:
    // Wait up to 10 seconds for the SIM to be initialized.
    40.repeat:
      catch --unwind=(: it == DEADLINE-EXCEEDED-ERROR):
        r := session.read "+CPIN"
        return
      sleep --ms=250

  /**
  Sends the $command that looks up the address of a host, and waits for the
    address.

  The drivers must call $set-lookup-result_ when the modem reports the result.

  The modem accepts the command immediately, and reports the result later without
    a hint to which command it belongs. If a lookup was interrupted, then this
    function first waits for its result, so that the caller doesn't get the
    address of another host.

  Must not be called by multiple tasks at the same time.
  */
  lookup_ command/at.Command -> string:
    wait-for-urc_:
      while lookup-result_ and Time.monotonic-us < lookup-deadline_: sleep --ms=50
    result := monitor.Latch
    at_.do: | session/at.Session |
      is-sent := false
      // The result can arrive together with the response to the command.
      lookup-result_ = result
      try:
        session.send command --atomic
        is-sent = true
      finally:
        if not is-sent: lookup-result_ = null
      lookup-deadline_ = Time.monotonic-us + LOOKUP-TIMEOUT_.in-us
    return wait-for-urc_: result.get

  set-lookup-result_ value/string --exception/bool=false -> none:
    result := lookup-result_
    if not result: return
    lookup-result_ = null
    result.set value --exception=exception

  wait-for-urc_ --session/at.Session?=null [block]:
    while true:
      catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
        with-timeout --ms=1000:
          return block.call
      // Ping every second
      if session: session.action "" --no-check
      else: at_.do: ping_ it

  /**
  Checks that the modem is still alive.

  Without this check, nobody would find out that the modem crashed or lost its
    power, as it can't report any more that the sockets are closed.
  */
  ping_ session/at.Session -> none:
    if session.action "" --no-check:
      unanswered-pings_ = 0
      return
    unanswered-pings_++
    if unanswered-pings_ < MAX-UNANSWERED-PINGS_: return
    logger.warn "modem doesn't answer any more"
    session.close

  connect_ session/at.Session --operator/Operator? --psm/bool -> none:
    failed-to-connect = true
    is-lte-connection_ = false

    done := monitor.Latch
    registrations := { "+CEREG" }
    if support-gsm_: registrations.add "+CGREG"
    failed := {}

    registrations.do: | command/string |
      session.register-urc command::
        state := it.first
        if state == 1 or state == 5:
          failed.remove command
          done.set command
        else if state == 3 or state == 80:
          failed.add command
          error := state == 3 ? REGISTRATION-DENIED-ERROR : "connection lost"
          // If all registrations have failed, we report the last error.
          if failed.size == registrations.size: done.set --exception error

    try:
      // Enable registration events.
      registrations.do: session.set it [2]

      if not psm:
        command := operator
            ? COPS.manual operator.op --rat=operator.rat
            : COPS.automatic
        send-abortable_ session command

      check-registration_ session registrations done

      wait-for-urc_ --session=session:
        if done.get == "+CGREG":
          is-lte-connection_ = true
          use-psm = false

    finally:
      // TODO(kasper): Should we unregister the interest in the events?
      registrations.do: session.unregister-urc it

    on-connected_ session
    failed-to-connect = false

  /**
  Checks whether the modem is already registered on any of the $registrations.

  When a modem is already registered (for example, after a warm restart), it
    may not emit a new registration URC after enabling events or sending
    `AT+COPS`. Querying the current status catches that case so $connect_
    doesn't wait indefinitely for a URC that never arrives.
  */
  check-registration_ session/at.Session registrations/Set done/monitor.Latch -> none:
    registrations.do: | command/string |
      if done.has-value: return
      result := session.read command --no-check
      if not result: continue.do
      result.responses.do: | response/List |
        // Read response is "+CEREG: <n>,<stat>[,...]" (stat at index 1).
        // If an unsolicited URC "+CEREG: <stat>[,...]" raced with the read,
        // stat is at index 0 (single element or followed by non-int <lac>).
        state := null
        if response.size >= 2 and response[1] is int:
          state = response[1]
        else if response.size >= 1 and response[0] is int:
          state = response[0]
        if state == 1 or state == 5:
          done.set command
          return

  send-abortable_ session/at.Session command/at.Command -> at.Result:
    try:
      return session.send command
    finally: | is-exception exception |
      if is-exception and exception.value == at.COMMAND-TIMEOUT-ERROR:
        on-aborted-command session command

  on-aborted-command session/at.Session command/at.Command -> none:
    // Do nothing by default.

  abstract set-baud-rate_ session/at.Session baud-rate/int

  abstract network-name -> string
  abstract network-interface -> net.Interface

  // Dummy implementations.
  power-on -> none:
  power-off -> none:
  reset -> none:
  is-powered-off -> bool?:
    return null

  /**
  Called when the driver has connected.
  */
  abstract on-connected_ session/at.Session

interface Constants:
  RatCatM1 -> int?

class CFUN extends at.Command:
  static TIMEOUT ::= Duration --m=3

  constructor.offline:
    super.set "+CFUN" --parameters=[0] --timeout=TIMEOUT

  constructor.online --reset=false:
    params := [1]
    if reset: params.add 1
    super.set "+CFUN" --parameters=params --timeout=TIMEOUT

  constructor.airplane:
    super.set "+CFUN" --parameters=[4] --timeout=TIMEOUT

  constructor.reset --reset-sim/bool=false:
    super.set "+CFUN" --parameters=[reset-sim ? 16 : 15] --timeout=TIMEOUT

  constructor.get:
    super.read "+CFUN" --timeout=TIMEOUT

class COPS extends at.Command:
  // COPS times out after 180s, but since it can be aborted, any timeout can be used.
  static MAX-TIMEOUT ::= Duration --m=3
  static FORMAT-NUMERIC ::= 2

  constructor.manual operator --rat=null:
    args := [1, FORMAT-NUMERIC, operator]
    if rat: args.add rat
    super.set "+COPS" --parameters=args --timeout=compute-timeout

  constructor.automatic:
    super.set "+COPS" --parameters=[0, FORMAT-NUMERIC] --timeout=compute-timeout

  constructor.deregister:
    super.set "+COPS" --parameters=[2] --timeout=compute-timeout

  constructor.scan:
    super.test "+COPS" --timeout=compute-timeout

  constructor.read:
    super.read "+COPS" --timeout=compute-timeout

  // We use the deadline in the task to let the AT processor know that we can abort
  // the COPS operation by sending more AT commands.
  static compute-timeout -> Duration:
    if Task.current.deadline == null:
      return MAX-TIMEOUT
    else:
      return min MAX-TIMEOUT (Duration --us=(Task.current.deadline - Time.monotonic-us))
