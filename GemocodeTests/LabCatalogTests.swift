import XCTest
@testable import Gemocode

final class LabCatalogTests: XCTestCase {

    func testReferenceFindsKnownTestByID() throws {
        let hemoglobin = try XCTUnwrap(LabCatalog.reference(for: "hemoglobin"))
        XCTAssertEqual(hemoglobin.name, "Hemoglobin")
        XCTAssertEqual(hemoglobin.shortName, "Hgb")
        XCTAssertEqual(hemoglobin.category, .hematology)
    }

    func testReferenceIsCaseInsensitive() throws {
        let mixedCase = try XCTUnwrap(LabCatalog.reference(for: "HeMoGlObIn"))
        XCTAssertEqual(mixedCase.id, "hemoglobin")
    }

    func testReferenceReturnsNilForUnknownID() {
        XCTAssertNil(LabCatalog.reference(for: "not_a_real_test"))
    }

    func testSearchByPartialName() {
        let results = LabCatalog.search("gluc")
        XCTAssertTrue(results.contains { $0.id == "fastingGlucose" })
    }

    func testSearchByShortName() {
        let results = LabCatalog.search("hgb")
        XCTAssertTrue(results.contains { $0.id == "hemoglobin" })
    }

    func testSearchWithEmptyQueryReturnsAllTests() {
        let results = LabCatalog.search("")
        XCTAssertEqual(results.count, LabCatalog.tests.count)
    }

    func testSearchWithNoMatchesReturnsEmpty() {
        let results = LabCatalog.search("zzzznonexistent")
        XCTAssertTrue(results.isEmpty)
    }

    func testAllRangesAreSaneWhereBothBoundsExist() {
        for test in LabCatalog.tests {
            if let common = test.commonRange {
                XCTAssertLessThanOrEqual(common.lowerBound, common.upperBound, "commonRange for \(test.id)")
            }
            if let male = test.maleRange {
                XCTAssertLessThanOrEqual(male.lowerBound, male.upperBound, "maleRange for \(test.id)")
            }
            if let female = test.femaleRange {
                XCTAssertLessThanOrEqual(female.lowerBound, female.upperBound, "femaleRange for \(test.id)")
            }
        }
    }

    func testTestsInCategoryFiltersCorrectly() {
        let hematologyTests = LabCatalog.tests(in: .hematology)
        XCTAssertFalse(hematologyTests.isEmpty)
        XCTAssertTrue(hematologyTests.allSatisfy { $0.category == .hematology })
    }

    func testReferenceRangeForSexFallsBackToCommonRange() throws {
        let glucose = try XCTUnwrap(LabCatalog.reference(for: "fastingGlucose"))
        XCTAssertEqual(glucose.referenceRange(for: .male), glucose.commonRange)
        XCTAssertEqual(glucose.referenceRange(for: .female), glucose.commonRange)
        XCTAssertEqual(glucose.referenceRange(for: .unspecified), glucose.commonRange)
    }

    func testReferenceRangeForSexUsesSexSpecificRangeWhenAvailable() throws {
        let hemoglobin = try XCTUnwrap(LabCatalog.reference(for: "hemoglobin"))
        XCTAssertEqual(hemoglobin.referenceRange(for: .male), hemoglobin.maleRange)
        XCTAssertEqual(hemoglobin.referenceRange(for: .female), hemoglobin.femaleRange)
    }

    // MARK: LabSynonyms

    func testSynonymsMatchAliasedLowercasedLine() throws {
        let match = try XCTUnwrap(LabSynonyms.match(in: "a1c 5.4 %"))
        XCTAssertEqual(match.reference.id, "hba1c")
    }

    func testSynonymsMatchCatalogShortName() throws {
        let match = try XCTUnwrap(LabSynonyms.match(in: "hgb 13.5 g/dl"))
        XCTAssertEqual(match.reference.id, "hemoglobin")
    }

    func testSynonymsMatchSupplementableNutrientMarkers() throws {
        let expected: [(line: String, id: String)] = [
            ("transferrin saturation 12 %", "transferrinSaturation"),
            ("iron saturation 12 %", "transferrinSaturation"),
            ("tsat 12 %", "transferrinSaturation"),
            ("насыщение трансферрина 12 %", "transferrinSaturation"),
            ("zinc 70 ug/dl", "zinc"),
            ("цинк 11.5 мкмоль/л", "zinc"),
            ("selenium 95 ug/l", "selenium"),
            ("селен 95 мкг/л", "selenium"),
            ("vitamin c 0.9 mg/dl", "vitaminC"),
            ("аскорбиновая кислота 0.9", "vitaminC"),
            ("vitamin b6 45 nmol/l", "vitaminB6"),
            ("витамин в6 45 нмоль/л", "vitaminB6")
        ]
        for (line, id) in expected {
            let match = try XCTUnwrap(LabSynonyms.match(in: line), line)
            XCTAssertEqual(match.reference.id, id, line)
        }
        // Plain serum iron and B12 still route to their own entries.
        XCTAssertEqual(LabSynonyms.match(in: "iron 80 ug/dl")?.reference.id, "iron")
        XCTAssertEqual(LabSynonyms.match(in: "vitamin b12 400 pg/ml")?.reference.id, "vitaminB12")
    }

    func testSupplementableNutrientUnitConversions() {
        XCTAssertEqual(LabUnitConversion.convert(12, id: "zinc", searchText: "12 µmol/l"), 78.456, accuracy: 0.001)
        XCTAssertEqual(LabUnitConversion.convert(50, id: "vitaminC", searchText: "50 µmol/l"), 0.8806, accuracy: 0.001)
        XCTAssertEqual(LabUnitConversion.convert(9, id: "vitaminC", searchText: "9 mg/l"), 0.9, accuracy: 0.0001)
        XCTAssertEqual(LabUnitConversion.convert(1.2, id: "selenium", searchText: "1.2 µmol/l"), 94.764, accuracy: 0.001)
        XCTAssertEqual(LabUnitConversion.convert(10, id: "vitaminB6", searchText: "10 ng/ml"), 40.463, accuracy: 0.01)
        XCTAssertEqual(LabUnitConversion.convert(45, id: "vitaminB6", searchText: "45 nmol/l"), 45)
    }

    func testSynonymsMatchReturnsNilWhenNothingMatches() {
        XCTAssertNil(LabSynonyms.match(in: "patient name: john doe"))
    }

    func testSynonymsRespectsWordBoundaries() {
        // "iron" should not match inside "environment".
        XCTAssertNil(LabSynonyms.match(in: "environment report"))
    }
}
