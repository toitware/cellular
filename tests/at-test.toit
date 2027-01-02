// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.
import cellular.base.at
import expect show *
import log

import .fake-modem

main:
  test-parse
  test-session

parse line/string --plain/bool=false -> List:
  return at.parse-response line.to-byte-array --plain=plain

test-parse:
  expect-structural-equals [0, "a", null, 7, "x"] (parse "0,\"a\",,7,x")
  expect-structural-equals [1.5, -3] (parse "1.5, -3  ")
  expect-structural-equals ["", 1] (parse "\"\",1")
  expect-structural-equals ["0", "a", "7"] (parse "0,\"a\",7" --plain)
  // Lists, with and without a separating comma.
  expect-structural-equals [[2, "A", 0], [1, "B", 7], 3] (parse "(2,\"A\",0),(1,\"B\",7),3")
  expect-structural-equals [[1, 2], [3]] (parse "(1,2)(3)")

  // Separators in strings.
  expect-structural-equals [0, "a,b", 7] (parse "0,\"a,b\",7")
  expect-structural-equals [[2, "A (B), C", 0], 1] (parse "(2,\"A (B), C\",0),1")

  // Not a number.
  expect-structural-equals ["ip", "10.1.2.3"] (parse "\"ip\",10.1.2.3")

  // Lines that were cut off.
  expect-structural-equals [0, ""] (parse "0,\"")
  expect-structural-equals [0, "ab"] (parse "0,\"ab")
  expect-structural-equals [[0, 1]] (parse "(0,1")
  expect-structural-equals [0] (parse "0, ")
  expect-structural-equals [1, 2] (parse "1, 2, ")
  expect-structural-equals [0] (parse "0,")
  expect-structural-equals [] (parse "   ")
  expect-structural-equals [[]] (parse "(")

test-session:
  modem := FakeModem:: "OK"
  session := at.Session modem.in modem.out --logger=(log.default.with-level log.INFO-LEVEL)
  received := []
  session.register-urc "+CUSD":: received.add it
  session.register-urc "+LAST":: received.add it
  try:
    // Texts of the operator.
    modem.send "+CUSD: 0,\"Balance: 5,20.50 EUR\",15"
    // Bytes that aren't valid UTF-8.
    modem.send-raw #['\r', '\n', '+', 'A', 0xff, ':', ' ', '1', '\r', '\n']
    modem.send-raw #['\r', '\n', '+', 'A', 0xff, '\r', '\n']
    modem.send "+LAST: 1"
    session.action ""
    expect-structural-equals [[0, "Balance: 5,20.50 EUR", 15], [1]] received

    // The command fails, but the session must survive.
    error := catch: session.action "+FAIL"
    expect-null error
    expect-not session.is-closed
  finally:
    session.close
    modem.close
