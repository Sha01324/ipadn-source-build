from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]


class DecryptedIPASourceContractTests(unittest.TestCase):
    def test_page_only_shows_current_verified_success_outputs(self):
        source = (ROOT / "iPadn/Views/DecryptedIPAsView.swift").read_text()
        self.assertIn("DecryptOutcomeStyle(record) == .success", source)
        self.assertIn("presentation.currentOutput(record)", source)
        self.assertIn("record.outputIdentity", source)
        self.assertIn("PackageOutputPolicy.matches(identity, url: file)", source)
        self.assertIn("navigation.push(.record(record.id))", source)
        self.assertIn("此页不直接删除文件", source)

    def test_duplicate_gate_is_source_and_output_identity_scoped(self):
        source = (ROOT / "iPadn/Views/FairPlayPresentation.swift").read_text()
        model = (ROOT / "iPadn/Services/FairPlay/DecryptRecord.swift").read_text()
        self.assertIn("record.sourceIdentity == sourceIdentity", source)
        self.assertIn("record.sourcePath == sourcePath", source)
        self.assertIn("matchingSuccessfulOutput(for: url)", source)
        self.assertIn("record.sourceIdentity = signature(url)", source)
        self.assertIn("var sourceIdentity: String? = nil", model)
        self.assertIn("PackageOutputPolicy.matches(identity, url: file)", source)


if __name__ == "__main__":
    unittest.main()
