import XCTest
import SwiftData
@testable import Gemocode

/// Coverage for `ActionPlan`: the rule-based, deterministic engine behind the
/// premium "Action plan" screen. Mirrors the `AnalysisEngineTests` /
/// `RetestScheduleTests` pattern — fixed dates built from `DateComponents`,
/// an in-memory `ModelContainer` retained for the test's lifetime, and no
/// force-unwraps besides `XCTUnwrap`.
@MainActor
final class ActionPlanTests: XCTestCase {

    var container: ModelContainer!
    var context: ModelContext!

    /// Deterministic "today", mid-month so month-based retest-date math never
    /// clips against a short month.
    var fixedNow: Date!

    override func setUpWithError() throws {
        try super.setUpWithError()
        container = try ModelContainer(
            for: HealthProfile.self,
                 MedicalReport.self,
                 LabResult.self,
                 ReportAttachment.self,
                 VitalSample.self,
                 Medication.self,
                 HealthGoal.self,
                 SymptomEntry.self,
                 Appointment.self,
                 ScoreSnapshot.self,
                 Reminder.self,
                 ReminderCompletion.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        context = container.mainContext
        fixedNow = try date(year: 2025, month: 7, day: 15)
    }

    override func tearDownWithError() throws {
        context = nil
        container = nil
        fixedNow = nil
        try super.tearDownWithError()
    }

    // MARK: Helpers

    private func date(year: Int, month: Int, day: Int, hour: Int = 9) throws -> Date {
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        return try XCTUnwrap(Calendar.current.date(from: comps))
    }

    /// Builds and inserts a `MedicalReport` carrying one `LabResult` per
    /// `(catalogID, value, unit)` triple, mirroring `RetestScheduleTests`'s
    /// `makeReport` helper.
    private func makeReport(date: Date, results: [(catalogID: String, value: Double, unit: String)]) -> MedicalReport {
        let report = MedicalReport(title: "Panel", category: .labReport, date: date)
        context.insert(report)
        for result in results {
            report.labResults.append(LabResult(catalogID: result.catalogID, value: result.value, unit: result.unit, date: date))
        }
        return report
    }

    /// Builds the `HealthReview` that feeds `ActionPlan.generate`, so each
    /// test only has to describe its lab results / medications.
    private func review(
        profile: HealthProfile? = nil,
        reports: [MedicalReport] = [],
        medications: [Medication] = []
    ) -> HealthReview {
        AnalysisEngine.generateReview(
            profile: profile,
            reports: reports,
            vitals: [],
            medications: medications,
            now: fixedNow
        )
    }

    // MARK: Healthy profile

    func testHealthyProfileProducesEmptyPlanAndEmptyKeepWatching() throws {
        let profile = HealthProfile()
        profile.heightCm = 175
        context.insert(profile)

        // A normal hemoglobin and a normal (in-range) vitamin D — a
        // whitelisted nutrient that's fine should never produce a plan item.
        let report = makeReport(date: fixedNow, results: [
            (catalogID: "hemoglobin", value: 14, unit: "g/dL"),
            (catalogID: "vitaminD", value: 50, unit: "ng/mL")
        ])
        try context.save()

        let healthReview = review(profile: profile, reports: [report])
        let plan = ActionPlan.generate(review: healthReview, medications: [], now: fixedNow)

        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertTrue(plan.keepWatching.isEmpty)
        XCTAssertFalse(plan.interactionCheck.wasChecked)
        XCTAssertTrue(plan.interactionCheck.warnings.isEmpty)
    }

    // MARK: Low vitamin D

    func testLowVitaminDProducesD3PlanItemWithDoseRangeAndRetestDate() throws {
        let report = makeReport(date: fixedNow, results: [
            (catalogID: "vitaminD", value: 15, unit: "ng/mL")
        ])
        try context.save()

        let healthReview = review(reports: [report])
        let plan = ActionPlan.generate(review: healthReview, medications: [], now: fixedNow)

        XCTAssertEqual(plan.items.count, 1)
        let item = try XCTUnwrap(plan.items.first)
        XCTAssertEqual(item.labTestID, "vitamind")
        XCTAssertEqual(item.currentValue, 15)
        XCTAssertEqual(item.status, .low)
        XCTAssertEqual(item.supplementForm, .vitaminD3)
        XCTAssertEqual(item.doseLow, 1000)
        XCTAssertEqual(item.doseHigh, 2000)
        XCTAssertEqual(item.doseUnit, .iu)
        XCTAssertEqual(item.frequency, .daily)
        XCTAssertEqual(item.timing, .withFattyMeal)

        // RetestSchedule defines a real 12-month cadence for vitamin D.
        let expectedRetest = try XCTUnwrap(Calendar.current.date(byAdding: .month, value: 12, to: fixedNow))
        XCTAssertEqual(item.suggestedRetestDate, expectedRetest)

        XCTAssertTrue(plan.keepWatching.isEmpty)
    }

    // MARK: Low ferritin

    func testLowFerritinProducesIronPlanItem() throws {
        let profile = HealthProfile()
        profile.sex = .female
        context.insert(profile)

        let report = makeReport(date: fixedNow, results: [
            (catalogID: "ferritin", value: 5, unit: "ng/mL")
        ])
        try context.save()

        let healthReview = review(profile: profile, reports: [report])
        let plan = ActionPlan.generate(review: healthReview, medications: [], now: fixedNow)

        XCTAssertEqual(plan.items.count, 1)
        let item = try XCTUnwrap(plan.items.first)
        XCTAssertEqual(item.labTestID, "ferritin")
        XCTAssertEqual(item.supplementForm, .ironBisglycinate)
        XCTAssertEqual(item.doseLow, 18)
        XCTAssertEqual(item.doseHigh, 27)
        XCTAssertEqual(item.doseUnit, .mg)
        XCTAssertEqual(item.frequency, .everyOtherDay)
        XCTAssertEqual(item.timing, .emptyStomachWithVitaminC)

        // RetestSchedule has no cadence for ferritin (situational marker,
        // rechecked after an abnormal result) — ActionPlan falls back to a
        // conservative 3-month recheck window.
        let expectedRetest = try XCTUnwrap(Calendar.current.date(byAdding: .month, value: 3, to: fixedNow))
        XCTAssertEqual(item.suggestedRetestDate, expectedRetest)
        XCTAssertNil(RetestSchedule.intervalMonths(for: "ferritin"))
    }

    // MARK: Every supplementable nutrient marker

    /// One LOW value per newly whitelisted nutrient produces exactly one
    /// plan item with that nutrient's label dose range, and no
    /// keep-watching leftovers.
    func testLowZincSeleniumVitaminCAndB6EachProduceTheirSupplement() throws {
        let report = makeReport(date: fixedNow, results: [
            (catalogID: "zinc", value: 45, unit: "µg/dL"),
            (catalogID: "selenium", value: 50, unit: "µg/L"),
            (catalogID: "vitaminC", value: 0.2, unit: "mg/dL"),
            (catalogID: "vitaminB6", value: 12, unit: "nmol/L")
        ])
        try context.save()

        let plan = ActionPlan.generate(review: review(reports: [report]), medications: [], now: fixedNow)

        XCTAssertEqual(Set(plan.items.map(\.supplementForm)), [.zinc, .selenium, .vitaminC, .vitaminB6])
        XCTAssertEqual(plan.items.count, 4)
        XCTAssertTrue(plan.keepWatching.isEmpty)

        let zinc = try XCTUnwrap(plan.items.first { $0.supplementForm == .zinc })
        XCTAssertEqual(zinc.doseLow, 15)
        XCTAssertEqual(zinc.doseHigh, 25)
        XCTAssertEqual(zinc.doseUnit, .mg)
        XCTAssertEqual(zinc.timing, .withFood)

        let selenium = try XCTUnwrap(plan.items.first { $0.supplementForm == .selenium })
        XCTAssertEqual(selenium.doseLow, 50)
        XCTAssertEqual(selenium.doseHigh, 100)
        XCTAssertEqual(selenium.doseUnit, .mcg)

        let vitaminC = try XCTUnwrap(plan.items.first { $0.supplementForm == .vitaminC })
        XCTAssertEqual(vitaminC.doseLow, 100)
        XCTAssertEqual(vitaminC.doseHigh, 500)
        XCTAssertEqual(vitaminC.doseUnit, .mg)

        // Stays under the 12 mg/day adult upper level for vitamin B6.
        let vitaminB6 = try XCTUnwrap(plan.items.first { $0.supplementForm == .vitaminB6 })
        XCTAssertEqual(vitaminB6.doseLow, 2)
        XCTAssertEqual(vitaminB6.doseHigh, 10)
        XCTAssertEqual(vitaminB6.doseUnit, .mg)

        let expectedRetest = try XCTUnwrap(Calendar.current.date(byAdding: .month, value: 3, to: fixedNow))
        XCTAssertTrue(plan.items.allSatisfy { $0.suggestedRetestDate == expectedRetest })
    }

    func testLowTransferrinSaturationAloneProducesIronPlanItem() throws {
        let report = makeReport(date: fixedNow, results: [
            (catalogID: "transferrinSaturation", value: 8, unit: "%")
        ])
        try context.save()

        let plan = ActionPlan.generate(review: review(reports: [report]), medications: [], now: fixedNow)

        XCTAssertEqual(plan.items.count, 1)
        XCTAssertEqual(plan.items.first?.supplementForm, .ironBisglycinate)
        XCTAssertEqual(plan.items.first?.labTestID, "transferrinsaturation")
        XCTAssertTrue(plan.keepWatching.isEmpty)
    }

    /// Low serum iron next to HIGH ferritin is not an iron-deficiency
    /// picture, so no iron is suggested and both markers are only watched.
    func testLowIronWithHighFerritinProducesNoIronSupplement() throws {
        let report = makeReport(date: fixedNow, results: [
            (catalogID: "iron", value: 30, unit: "µg/dL"),
            (catalogID: "ferritin", value: 900, unit: "ng/mL")
        ])
        try context.save()

        let plan = ActionPlan.generate(review: review(reports: [report]), medications: [], now: fixedNow)

        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertEqual(Set(plan.keepWatching.map(\.labTestID)), ["iron", "ferritin"])
    }

    /// A HIGH reading on a supplementable nutrient is never a supplement.
    func testHighZincAndHighSeleniumAreKeepWatchingOnly() throws {
        let report = makeReport(date: fixedNow, results: [
            (catalogID: "zinc", value: 180, unit: "µg/dL"),
            (catalogID: "selenium", value: 260, unit: "µg/L")
        ])
        try context.save()

        let plan = ActionPlan.generate(review: review(reports: [report]), medications: [], now: fixedNow)

        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertEqual(Set(plan.keepWatching.map(\.labTestID)), ["zinc", "selenium"])
    }

    /// Markers that need a clinician stay off the whitelist even when LOW
    /// and even where an over-the-counter product exists.
    func testDoctorOnlyMarkersNeverProduceSupplements() throws {
        let report = makeReport(date: fixedNow, results: [
            (catalogID: "potassium", value: 3.0, unit: "mEq/L"),
            (catalogID: "calcium", value: 7.9, unit: "mg/dL"),
            (catalogID: "sodium", value: 130, unit: "mEq/L"),
            (catalogID: "hemoglobin", value: 10.0, unit: "g/dL"),
            (catalogID: "albumin", value: 2.9, unit: "g/dL"),
            (catalogID: "creatinine", value: 2.4, unit: "mg/dL"),
            (catalogID: "alt", value: 140, unit: "U/L"),
            (catalogID: "tsh", value: 9.0, unit: "mIU/L")
        ])
        try context.save()

        let plan = ActionPlan.generate(review: review(reports: [report]), medications: [], now: fixedNow)

        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertEqual(plan.keepWatching.count, 8)
    }

    // MARK: High HbA1c — keep watching only, never a supplement

    func testHighHbA1cProducesKeepWatchingOnlyNoSupplement() throws {
        let report = makeReport(date: fixedNow, results: [
            (catalogID: "hba1c", value: 7.0, unit: "%")
        ])
        try context.save()

        let healthReview = review(reports: [report])
        let plan = ActionPlan.generate(review: healthReview, medications: [], now: fixedNow)

        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertEqual(plan.keepWatching.count, 1)
        let watched = try XCTUnwrap(plan.keepWatching.first)
        XCTAssertEqual(watched.labTestID, "hba1c")
        XCTAssertEqual(watched.status, .high)

        // RetestSchedule's real 6-month HbA1c cadence.
        let expectedRetest = try XCTUnwrap(Calendar.current.date(byAdding: .month, value: 6, to: fixedNow))
        XCTAssertEqual(watched.suggestedRetestDate, expectedRetest)
    }

    // MARK: Interaction check

    /// `MedicationInteractions`'s rule table currently has no entries keyed
    /// to iron, magnesium, vitamin D, B12, or folate tokens (only a dormant
    /// "levothyroxine" synonym with no paired rule — confirmed by reading
    /// the full rule table), so no combination of our whitelisted
    /// supplements can produce a hit without editing that file, which is out
    /// of scope here. This test instead proves the check plumbing end to
    /// end: a real, pre-existing rule (warfarin + NSAID, already covered by
    /// `MedicationInteractionsTests`) fires in the same pass that recommends
    /// an iron supplement for low ferritin, confirming `ActionPlan` unions
    /// supplement identifiers with active medication names and calls
    /// straight through to `MedicationInteractions.check`.
    func testInteractionCheckSurfacesRealMedicationConflictAlongsideSupplement() throws {
        let warfarin = Medication(name: "Warfarin", startDate: fixedNow.addingTimeInterval(-30 * 86_400))
        let ibuprofen = Medication(name: "Ibuprofen", startDate: fixedNow.addingTimeInterval(-10 * 86_400))
        context.insert(warfarin)
        context.insert(ibuprofen)

        let report = makeReport(date: fixedNow, results: [
            (catalogID: "ferritin", value: 5, unit: "ng/mL")
        ])
        try context.save()

        let medications = [warfarin, ibuprofen]
        let healthReview = review(reports: [report], medications: medications)
        let plan = ActionPlan.generate(review: healthReview, medications: medications, now: fixedNow)

        XCTAssertEqual(plan.items.count, 1)
        XCTAssertEqual(plan.items.first?.supplementForm, .ironBisglycinate)

        XCTAssertTrue(plan.interactionCheck.wasChecked)
        XCTAssertEqual(plan.interactionCheck.warnings.count, 1)
        let warning = try XCTUnwrap(plan.interactionCheck.warnings.first)
        XCTAssertEqual(warning.severity, .major)
        XCTAssertEqual(warning.drugA, "Warfarin")
        XCTAssertEqual(warning.drugB, "Ibuprofen")
    }

    /// Distinguishes "checked, none found" (there was a supplement to check,
    /// no medications, and no hit came back) from "not checked" (nothing at
    /// all to check).
    func testInteractionCheckDistinguishesCheckedNoneFoundFromNotChecked() throws {
        let report = makeReport(date: fixedNow, results: [
            (catalogID: "vitaminD", value: 15, unit: "ng/mL")
        ])
        try context.save()

        let reviewWithSupplement = review(reports: [report])
        let planChecked = ActionPlan.generate(review: reviewWithSupplement, medications: [], now: fixedNow)
        XCTAssertTrue(planChecked.interactionCheck.wasChecked)
        XCTAssertTrue(planChecked.interactionCheck.warnings.isEmpty)

        let emptyReview = review()
        let planNotChecked = ActionPlan.generate(review: emptyReview, medications: [], now: fixedNow)
        XCTAssertFalse(planNotChecked.interactionCheck.wasChecked)
        XCTAssertTrue(planNotChecked.interactionCheck.warnings.isEmpty)
    }

    // MARK: Determinism

    func testGenerateIsDeterministicForIdenticalInputs() throws {
        let profile = HealthProfile()
        profile.sex = .female
        context.insert(profile)

        let warfarin = Medication(name: "Warfarin", startDate: fixedNow.addingTimeInterval(-30 * 86_400))
        let ibuprofen = Medication(name: "Ibuprofen", startDate: fixedNow.addingTimeInterval(-10 * 86_400))
        context.insert(warfarin)
        context.insert(ibuprofen)

        let report = makeReport(date: fixedNow, results: [
            (catalogID: "vitaminD", value: 15, unit: "ng/mL"),
            (catalogID: "ferritin", value: 5, unit: "ng/mL"),
            (catalogID: "hba1c", value: 7.0, unit: "%")
        ])
        try context.save()

        let medications = [warfarin, ibuprofen]
        let healthReview = review(profile: profile, reports: [report], medications: medications)

        let planA = ActionPlan.generate(review: healthReview, medications: medications, now: fixedNow)
        let planB = ActionPlan.generate(review: healthReview, medications: medications, now: fixedNow)

        XCTAssertEqual(planA.items, planB.items)
        XCTAssertEqual(planA.keepWatching, planB.keepWatching)
        XCTAssertEqual(planA.interactionCheck.wasChecked, planB.interactionCheck.wasChecked)
        XCTAssertEqual(planA.interactionCheck.warnings.map(\.explanation), planB.interactionCheck.warnings.map(\.explanation))
        XCTAssertEqual(planA.generatedAt, planB.generatedAt)
    }
}
