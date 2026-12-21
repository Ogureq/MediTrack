import Foundation
import UIKit
import Vision
import PDFKit

/// A lab value recognized in a scanned report attachment.
struct ScannedLabValue: Identifiable {
    let id = UUID()
    let reference: LabReference
    let value: Double
    let sourceLine: String
}

/// Recognizes text in report attachments (photos and PDFs) with the Vision
/// framework and extracts known lab values by matching lines against the
/// catalog via `LabSynonyms`.
enum LabScanService {

    static func scan(attachments: [(kind: AttachmentKind, data: Data)]) async -> [ScannedLabValue] {
        var lines: [String] = []
        for attachment in attachments {
            for image in images(from: attachment) {
                if let recognized = try? await recognizeLines(in: image) {
                    lines.append(contentsOf: recognized)
                }
            }
        }
        return parse(lines: lines)
    }

    // MARK: Rendering attachments to images

    private static func images(from attachment: (kind: AttachmentKind, data: Data)) -> [CGImage] {
        switch attachment.kind {
        case .image:
            if let cgImage = UIImage(data: attachment.data)?.cgImage {
                return [cgImage]
            }
            return []
        case .pdf:
            guard let document = PDFDocument(data: attachment.data) else { return [] }
            var result: [CGImage] = []
            for index in 0..<min(document.pageCount, 10) {
                guard let page = document.page(at: index) else { continue }
                let bounds = page.bounds(for: .mediaBox)
                let scale = 1600 / max(bounds.width, 1)
                let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
                if let cgImage = page.thumbnail(of: size, for: .mediaBox).cgImage {
                    result.append(cgImage)
                }
            }
            return result
        }
    }

    // MARK: OCR

    /// Groups OCR fragments (recognized text plus the Vision bounding box it
    /// was recognized in) into visual rows, and returns each row as a single
    /// string with its fragments joined left-to-right — turning a columnar
    /// layout (name / value / unit / reference-range each in their own Vision
    /// observation) back into one line per row so `parse(lines:)`'s
    /// same-line/next-line heuristic can associate a name with its value.
    ///
    /// Vision's bounding boxes are normalized (0...1 in both axes) with the
    /// origin at the BOTTOM-LEFT of the image and y increasing upward — so a
    /// fragment nearer the top of the page has a LARGER y, not a smaller one.
    ///
    /// Two fragments are treated as being on the same row when their
    /// vertical centers (`box.midY`) are within 60% of the smaller of the two
    /// fragments' box heights: tight enough that two genuinely distinct rows
    /// in a dense report don't merge, loose enough to absorb the small
    /// per-fragment vertical jitter Vision produces across one printed line.
    /// A fragment that is already a whole row on its own (e.g. a wide
    /// single-observation line, or a note/URL line with nothing else nearby
    /// in y) simply forms a row of one.
    ///
    /// - Parameter fragments: OCR fragments in no particular order.
    /// - Returns: one string per visual row, ordered top-to-bottom; within a
    ///   row, fragments are ordered left-to-right by `box.minX` and joined
    ///   with a single space. Empty input returns `[]`.
    static func assembleRows(_ fragments: [(text: String, box: CGRect)]) -> [String] {
        guard !fragments.isEmpty else { return [] }

        // Top-to-bottom means descending y — see the coordinate-space note above.
        let sortedByY = fragments.sorted { $0.box.midY > $1.box.midY }

        var rows: [[(text: String, box: CGRect)]] = []
        for fragment in sortedByY {
            if let lastRowIndex = rows.indices.last {
                // Compare against the fragment that opened the current row
                // (not the most-recently-added one) so the row's vertical
                // reference point stays fixed — deterministic, and immune to
                // gradual drift across a wide row with many fragments.
                let anchor = rows[lastRowIndex][0]
                let tolerance = 0.6 * min(anchor.box.height, fragment.box.height)
                if abs(fragment.box.midY - anchor.box.midY) <= tolerance {
                    rows[lastRowIndex].append(fragment)
                    continue
                }
            }
            rows.append([fragment])
        }

        return rows.map { row in
            row.sorted { $0.box.minX < $1.box.minX }
                .map(\.text)
                .joined(separator: " ")
        }
    }

    private static func recognizeLines(in image: CGImage) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                // Keep each observation's bounding box alongside its text so
                // columnar layouts (name / value / unit / reference-range in
                // separate boxes) can be reassembled into visual rows below —
                // Vision hands back an unordered bag of text observations,
                // not reading-order lines, so the raw strings alone can't be
                // associated with each other.
                let fragments: [(text: String, box: CGRect)] = (request.results as? [VNRecognizedTextObservation])?
                    .compactMap { observation in
                        guard let string = observation.topCandidates(1).first?.string else { return nil }
                        return (text: string, box: observation.boundingBox)
                    } ?? []
                continuation.resume(returning: assembleRows(fragments))
            }
            request.recognitionLevel = .accurate
            // Russian is Cyrillic-script and needs an explicit language hint;
            // Turkish is Latin-script and reads acceptably under English
            // recognition, so it is intentionally not added here — Vision's
            // supported-language list for .accurate on iOS 17 has not been
            // verified for "tr-TR", and an unsupported language code makes
            // perform(_:) throw.
            request.recognitionLanguages = ["en-US", "ru-RU"]
            request.automaticallyDetectsLanguage = true
            // Left off: language correction would try to "fix" Cyrillic
            // tokens (and numbers) against an English dictionary, which is
            // more likely to corrupt a lab value/label than help it.
            request.usesLanguageCorrection = false
            do {
                try VNImageRequestHandler(cgImage: image).perform([request])
            } catch {
                // When perform(_:) throws, the completion handler is never called.
                continuation.resume(throwing: error)
            }
        }
    }

    // MARK: Parsing

    /// Matches OCR'd lines against the lab catalog. When a matched line
    /// carries no number (label and value in separate columns), the next
    /// line is tried as the value.
    static func parse(lines: [String]) -> [ScannedLabValue] {
        var results: [ScannedLabValue] = []
        var seenIDs: Set<String> = []

        for (index, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            let lower = trimmed.lowercased()
            guard lower.count >= 3 else { continue }
            guard let (reference, range) = LabSynonyms.match(in: lower),
                  !seenIDs.contains(reference.id) else { continue }

            // Text to scan for a unit token: the matched line, plus the
            // fallback value line when the value came from there instead.
            var unitSearchText = lower
            var value = firstNumber(in: String(lower[range.upperBound...]))
            if value == nil, index + 1 < lines.count {
                let next = lines[index + 1].lowercased()
                if LabSynonyms.match(in: next) == nil {
                    value = firstNumber(in: next)
                    unitSearchText += " " + next
                }
            }
            guard var resolvedValue = value, resolvedValue > 0, resolvedValue < 1_000_000 else { continue }

            // Convert non-canonical (mostly Russian/European) units to the
            // catalog's canonical unit before the plausibility check below.
            resolvedValue = LabUnitConversion.convert(resolvedValue, id: reference.id, searchText: unitSearchText)

            // Discard values wildly outside the plausible range (dates, IDs…).
            // Checked AFTER unit conversion so e.g. a glucose of 5.4 mmol/L
            // (→ ~97 mg/dL) is judged against the mg/dL reference range,
            // not the raw mmol/L number.
            if let plausible = reference.referenceRange(for: nil), resolvedValue > plausible.upperBound * 50 {
                continue
            }

            seenIDs.insert(reference.id)
            results.append(ScannedLabValue(reference: reference, value: resolvedValue, sourceLine: trimmed))
        }
        return results
    }

    // MARK: - Public single-image OCR (additive)

    /// Public wrapper over the private `recognizeLines(in:)` OCR pass, for
    /// callers that need raw recognized lines from one already-in-memory
    /// image rather than the lab-catalog-matching `scan(attachments:)` path
    /// — e.g. `MedicationsView`'s prescription scan, which matches lines
    /// against `RxNameMatcher` instead of `LabSynonyms`. Downsamples first
    /// via `ImageDownsampler`, the same convention `ScanReportView` and
    /// `EditReportView` use before handing a camera/photo-library image to
    /// Vision, so a full-resolution capture never hits OCR at full size.
    /// Returns an empty array (never throws) when the image can't be
    /// encoded/decoded; only Vision's own recognition failure is rethrown.
    static func recognizeText(in image: UIImage) async throws -> [String] {
        guard let jpeg = image.jpegData(compressionQuality: 0.9) else { return [] }
        let downsampled = ImageDownsampler.downsampledJPEG(from: jpeg) ?? jpeg
        guard let cgImage = UIImage(data: downsampled)?.cgImage else { return [] }
        return try await recognizeLines(in: cgImage)
    }

    private static func firstNumber(in text: String) -> Double? {
        // Collect the raw token with its separators intact — normalizing
        // commas during the walk (the previous behavior) silently turned a
        // thousands-separated result into a fraction: "Ferritin 1,234"
        // became 1.234, a 1000x error the plausibility check can't catch
        // because it only rejects values that are too HIGH.
        var current = ""
        var found: String?
        for character in text {
            if character.isNumber || ((character == "." || character == ",") && !current.isEmpty) {
                current.append(character)
            } else if !current.isEmpty {
                found = current
                break
            }
        }
        if found == nil && !current.isEmpty {
            found = current
        }
        guard let token = found else { return nil }
        return Double(normalizedNumberToken(token))
    }

    /// Normalizes a raw numeric token's separators to a `Double`-parsable
    /// form, distinguishing a thousands comma from a decimal comma — lab
    /// reports in this app's supported languages use both ("1,234" is one
    /// thousand two hundred thirty-four; "5,4" is five point four).
    ///
    /// Rules, in order:
    /// - both `,` and `.` present: whichever comes LAST is the decimal
    ///   separator, the other is a grouping mark ("1,234.56" and "1.234,56"
    ///   both become 1234.56);
    /// - only commas, in a strict grouping shape (1-3 leading digits that
    ///   don't start with 0, then one or more groups of exactly 3):
    ///   thousands, so the commas are dropped;
    /// - any other comma: a decimal point.
    ///
    /// A lone `.` is always left as a decimal point — European
    /// dot-grouping ("1.234" meaning 1234) is genuinely ambiguous against a
    /// three-decimal result, and the existing behavior is the safer read.
    static func normalizedNumberToken(_ token: String) -> String {
        var token = token
        while token.hasSuffix(".") || token.hasSuffix(",") {
            token.removeLast()
        }
        let hasComma = token.contains(",")
        let hasDot = token.contains(".")

        if hasComma && hasDot {
            if token.lastIndex(of: ",")! > token.lastIndex(of: ".")! {
                return token.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
            }
            return token.replacingOccurrences(of: ",", with: "")
        }

        if hasComma {
            if isThousandsGrouped(token, separator: ",") {
                return token.replacingOccurrences(of: ",", with: "")
            }
            return token.replacingOccurrences(of: ",", with: ".")
        }

        return token
    }

    /// True when `token` reads as a grouped integer — "1,234", "12,345",
    /// "1,234,567" — and not as a decimal. A leading zero ("0,123") is
    /// never grouping, since no one writes zero thousand.
    private static func isThousandsGrouped(_ token: String, separator: Character) -> Bool {
        let parts = token.split(separator: separator, omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        guard let head = parts.first,
              (1...3).contains(head.count),
              head.first != "0",
              head.allSatisfy(\.isNumber) else { return false }
        return parts.dropFirst().allSatisfy { $0.count == 3 && $0.allSatisfy(\.isNumber) }
    }
}

/// Table-driven unit conversion for lab values reported in a non-canonical
/// unit — chiefly the mmol/L, µmol/L, and g/L units used on Russian/European
/// lab reports where `LabCatalog` stores the canonical value in mg/dL,
/// µg/dL, or g/dL. Applied only to catalog ids where BOTH the canonical
/// unit and a standard molar-conversion factor could be verified against
/// `LabCatalog`; see `LabScanService.parse` callers for where this is used.
///
/// Electrolytes reported in mmol/L whose catalog unit is already
/// numerically equivalent (sodium, potassium, chloride — mEq/L) have no
/// entry here on purpose: `convert` returns the value unchanged when an id
/// has no rule, which is exactly the desired pass-through behavior.
enum LabUnitConversion {

    /// One source-unit token (or spelling variant) plus the multiplier that
    /// turns a value reported in that unit into the catalog's canonical unit
    /// for a given test id.
    struct Rule {
        let tokens: [String]
        let multiplier: Double
    }

    /// Catalog id -> convertible source-unit rules. The search text (the
    /// matched OCR line, already lowercased) is scanned for each token in
    /// turn; the first one found wins.
    static let rules: [String: [Rule]] = [
        // mmol/L -> mg/dL (standard molar conversion factors).
        "fastingGlucose": [Rule(tokens: ["mmol/l", "ммоль/л"], multiplier: 18.016)],
        "totalCholesterol": [Rule(tokens: ["mmol/l", "ммоль/л"], multiplier: 38.67)],
        "ldlCholesterol": [Rule(tokens: ["mmol/l", "ммоль/л"], multiplier: 38.67)],
        "hdlCholesterol": [Rule(tokens: ["mmol/l", "ммоль/л"], multiplier: 38.67)],
        "triglycerides": [Rule(tokens: ["mmol/l", "ммоль/л"], multiplier: 88.57)],
        "calcium": [Rule(tokens: ["mmol/l", "ммоль/л"], multiplier: 4.008)],
        "magnesium": [Rule(tokens: ["mmol/l", "ммоль/л"], multiplier: 2.431)],
        // Urea (mmol/L) -> Blood Urea Nitrogen (mg/dL): the catalog's "bun"
        // id is nitrogen content, not whole-molecule urea, so the factor is
        // urea-mg/dL (×6.006) times the nitrogen fraction 28/60.06 (×0.4663)
        // = ×2.8 overall — the standard clinical urea(mmol/L)->BUN(mg/dL)
        // conversion factor.
        "bun": [Rule(tokens: ["mmol/l", "ммоль/л"], multiplier: 2.8)],

        // µmol/L -> mg/dL (creatinine, bilirubin, uric acid) or µg/dL (iron).
        "creatinine": [Rule(tokens: ["µmol/l", "umol/l", "мкмоль/л"], multiplier: 1 / 88.42)],
        "totalBilirubin": [Rule(tokens: ["µmol/l", "umol/l", "мкмоль/л"], multiplier: 1 / 17.104)],
        "uricAcid": [Rule(tokens: ["µmol/l", "umol/l", "мкмоль/л"], multiplier: 1 / 59.48)],
        "iron": [Rule(tokens: ["µmol/l", "umol/l", "мкмоль/л"], multiplier: 5.585)],
        // Supplement-addressable nutrients (molar masses: zinc 65.38,
        // ascorbic acid 176.12, selenium 78.97, pyridoxal 5'-phosphate 247.14).
        "zinc": [Rule(tokens: ["µmol/l", "umol/l", "мкмоль/л"], multiplier: 6.538)],
        "vitaminC": [
            Rule(tokens: ["µmol/l", "umol/l", "мкмоль/л"], multiplier: 176.12 / 10_000),
            Rule(tokens: ["mg/l", "мг/л"], multiplier: 0.1)
        ],
        "selenium": [Rule(tokens: ["µmol/l", "umol/l", "мкмоль/л"], multiplier: 78.97)],
        "vitaminB6": [Rule(tokens: ["ng/ml", "нг/мл", "µg/l", "ug/l", "мкг/л"], multiplier: 1 / 0.24714)],

        // g/L -> g/dL (divide by 10).
        "hemoglobin": [Rule(tokens: ["g/l", "г/л"], multiplier: 0.1)],
        "albumin": [Rule(tokens: ["g/l", "г/л"], multiplier: 0.1)],
        "totalProtein": [Rule(tokens: ["g/l", "г/л"], multiplier: 0.1)],
        "mchc": [Rule(tokens: ["g/l", "г/л"], multiplier: 0.1)]

        // Deliberately NOT converted (see LabScanService.swift file header
        // comment / PR notes for the full reasoning):
        //  - "iron" via mmol/L->mg/dL (×5.585): iron's catalog unit is
        //    µg/dL, not mg/dL, so that particular factor does not apply;
        //    the µmol/L->µg/dL rule above is the one that's actually used.
        //  - "phosphorus": commonly reported in mmol/L in Russian reports,
        //    but no factor for it was given/verified here, so it is left
        //    unconverted rather than guess at one.
        //  - "mchc": UK reports commonly print MCHC in g/L (e.g. 358 g/L);
        //    the catalog's canonical unit is g/dL, so it carries the same
        //    ×0.1 g/L rule as hemoglobin/albumin/totalProtein (rules are
        //    keyed per test id, so the shared "g/l" token is unambiguous).
    ]

    /// Converts `value` to the catalog's canonical unit for `id` if
    /// `searchText` (already lowercased) contains one of that id's
    /// recognized source-unit tokens. Returns `value` unchanged when there
    /// is no rule for `id`, or no token from its rules is found — which is
    /// also the correct behavior for units already matching the canonical
    /// unit (or electrolytes reported in mmol/L, numerically equal to their
    /// mEq/L canonical unit).
    static func convert(_ value: Double, id: String, searchText: String) -> Double {
        guard let candidateRules = rules[id] else { return value }
        for rule in candidateRules {
            for token in rule.tokens where containsToken(token, in: searchText) {
                return value * rule.multiplier
            }
        }
        return value
    }

    /// Same word-boundary rule as `LabSynonyms.match`: the characters
    /// immediately before/after the token (if any) must not be letters, so
    /// e.g. "г/л" doesn't fire inside "мг/л" or "мкг/л".
    private static func containsToken(_ token: String, in text: String) -> Bool {
        guard let range = text.range(of: token) else { return false }
        if range.lowerBound > text.startIndex, text[text.index(before: range.lowerBound)].isLetter {
            return false
        }
        if range.upperBound < text.endIndex, text[range.upperBound].isLetter {
            return false
        }
        return true
    }
}
