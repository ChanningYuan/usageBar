import Foundation
import XCTest
import usageBarCore
@testable import usageBarProviders

final class CursorCSVValidationTests: XCTestCase {
    private let columns = ["Date", "Model", "Input (w/ Cache Write)", "Input (w/o Cache Write)",
                           "Cache Read", "Output Tokens", "Total Tokens", "Cost"]
    private let fields = ["2026-10-03T12:00:00.123Z", "fixture-model", "2", "3", "4", "5", "14", "-"]
    private var header: String { columns.joined(separator: ",") }
    private var row: String { fields.joined(separator: ",") }

    private func assertFailure(_ csv: String, _ expected: ScanFailure,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try CursorCSV.parse(csv), file: file, line: line) {
            XCTAssertEqual(ScanFailure.classify($0), expected, file: file, line: line)
        }
    }

    func testRecognizedHeaderOnlyIsAValidEmptyReport() throws {
        XCTAssertTrue(try CursorCSV.parse(header).isEmpty)
        XCTAssertTrue(try CursorCSV.parse(header + "\r\n\r\n").isEmpty)
    }

    func testValidRowsPreserveAllTokenFieldsAndDedupeIdentity() throws {
        let events = try CursorCSV.parse(header + "\n" + row)
        let event = try XCTUnwrap(events.first)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(event.timestampISO, fields[0])
        XCTAssertEqual(event.model, fields[1])
        XCTAssertEqual(event.inputWithCache, 2)
        XCTAssertEqual(event.inputNoCache, 3)
        XCTAssertEqual(event.cacheRead, 4)
        XCTAssertEqual(event.output, 5)
        XCTAssertEqual(event.totalTokens, 14)
        XCTAssertEqual(event.cost, "-")
        XCTAssertEqual(event.dedupeKey, fields[0] + "|" + fields[1])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(event.toJSONLine().utf8)) as? [String: Any])
        XCTAssertEqual(CursorProvider.aggregate(objects: [object], provider: "cursor").first?.token, 14)
    }

    func testReorderedColumnsBOMCRLFAndQuotedFieldsAreSupported() throws {
        let indices = [7, 6, 1, 0, 2, 4, 5, 3]
        let reorderedHeader = indices.map { columns[$0].lowercased() }.joined(separator: ",")
        let reorderedRow = indices.map { fields[$0] }.joined(separator: ",")
        let event = try XCTUnwrap(CursorCSV.parse("\u{FEFF}" + reorderedHeader + "\r\n" + reorderedRow + "\r\n").first)
        XCTAssertEqual(event.totalTokens, 14)
        XCTAssertEqual(event.inputNoCache, 3)
        var quotedFields = fields
        quotedFields[1] = "\"fixture \"\"quoted\"\", model\""
        let quoted = try XCTUnwrap(CursorCSV.parse(header + "\n" + quotedFields.joined(separator: ",")).first)
        XCTAssertEqual(quoted.model, "fixture \"quoted\", model")
    }

    func testEmptyHTMLJSONAndUnknownBodiesAreNotValidZero() {
        for body in ["", "\n\r\n", " ", "<html><body>Sign in</body></html>", "{\"error\":\"login_required\"}", "unexpected response"] {
            XCTAssertThrowsError(try CursorCSV.parse(body), "Unknown body must not confirm zero usage")
        }
    }

    func testEveryUsedColumnIsRequiredAndDuplicatesAreRejected() {
        for removed in columns.indices {
            let truncated = columns.enumerated().filter { $0.offset != removed }.map(\.element).joined(separator: ",")
            assertFailure(truncated, .unsupportedFormat)
        }
        assertFailure(header + ",DATE", .unsupportedFormat)
    }

    func testUnknownOrMissingDatesCannotProduceUsageEvents() {
        for date in ["", "not-a-date", "2026-99-99T00:00:00Z", "123456"] {
            var values = fields
            values[0] = date
            assertFailure(header + "\n" + values.joined(separator: ","), .malformedData)
        }
    }

    func testMissingOrInvalidNumbersCannotBecomeZero() {
        for number in ["", "unknown", "-1", "1.5", "999999999999999999999999999"] {
            var values = fields
            values[6] = number
            assertFailure(header + "\n" + values.joined(separator: ","), .malformedData)
        }
    }

    func testExplicitZeroTokensRemainValid() throws {
        var values = fields
        for index in 2...6 { values[index] = "0" }
        let events = try CursorCSV.parse(header + "\n" + values.joined(separator: ","))
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.totalTokens, 0)
    }

    func testTruncatedExtraOrBrokenQuotedRowsAreRejected() {
        assertFailure(header + "\n" + fields.dropLast().joined(separator: ","), .malformedData)
        assertFailure(header + "\n" + row + ",extra", .malformedData)
        var values = fields
        values[1] = "\"unclosed"
        assertFailure(header + "\n" + values.joined(separator: ","), .malformedData)
        values[1] = "\"closed\"unexpected"
        assertFailure(header + "\n" + values.joined(separator: ","), .malformedData)
    }

    func testLaterInvalidRowRejectsTheWholeReportInsteadOfReturningPartialUsage() {
        assertFailure(header + "\n" + row + "\n" + "invalid", .malformedData)
    }

    func testCancellationIsPropagatedBeforeParsing() throws {
        let context = ScanContext(providerID: "cursor")
        context.cancel()
        XCTAssertThrowsError(try ScanContext.$current.withValue(context) {
            try CursorCSV.parse(header + "\n" + row)
        }) { XCTAssertEqual(ScanFailure.classify($0), .cancelled) }
    }
}
