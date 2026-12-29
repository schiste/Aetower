"""Keep search and page invalidations local to Storage's browsing views."""
from pathlib import Path
import re
import unittest


UI = Path(__file__).resolve().parents[2] / "macos/Sources/AetowerUI"


def compact(source):
    return re.sub(r"\s+", "", re.sub(r"//[^\n]*", "", source))


def check_parent(source):
    code = compact(source)
    if re.search(r"\bsearchText\b|\bbrowse\s*\.\s*(?:searchText|query)\b", source):
        raise AssertionError("bind and observe storage search in child views only")
    if re.search(
        r"filteredItems\(|storageItemMatchesSearch\(|visibleItems:visibleStorageItems\("
        r"|browse\.(?:localItems|localPage|serverItems)\(",
        code,
    ):
        raise AssertionError("defer storage filtering until a browsing child renders")
    if "storageItemsPage" in code or "loadStorageItemsPage(" in code:
        raise AssertionError("observe the server page only inside the explorer")
    if "@Stateprivatevarbrowse=StorageBrowseState()" not in code:
        raise AssertionError("own one browse state for the lifetime of the storage view")
    for name in ("StorageBrowseToolBand", "StorageBrowsePickers", "StorageExplorerTable", "StorageRawArtifacts"):
        if f"{name}(" not in code:
            raise AssertionError(f"mount {name} as a child")
    if code.count("visibleItems:{visibleStorageItems(from:report)}") != 2:
        raise AssertionError("defer moved-path checks for raw and local rows")


def check_explorer(source):
    code = compact(source)
    if "@Bindablevarbrowse:StorageBrowseState" not in code or "searchText:$browse.searchText" not in code:
        raise AssertionError("bind search inside the storage tool band")
    if "browse.serverItems(page.items)" not in code or "browse.localPage(in:visibleItems())" not in code:
        raise AssertionError("separate server page search from the local fallback")
    if "browse.localItems(" not in code or "state.loadStorageItemsPage(" not in code:
        raise AssertionError("keep raw filtering and server paging in the child views")
    key = "ReportKey(capturedAtMillis:report.capturedAtMillis,roots:report.roots)"
    if ".task(id:reportKey)" not in code or key not in code:
        raise AssertionError("reload the explorer on either a new report stamp or new roots")


class StorageBrowseTests(unittest.TestCase):
    def test_owner(self):
        check_parent((UI / "StorageView.swift").read_text())

    def test_explorer(self):
        views = UI / "StorageExplorerViews.swift"
        check_explorer(views.read_text() if views.is_file() else "")

    def test_retry_uses_the_failed_request(self):
        view = compact((UI / "StorageExplorerViews.swift").read_text())
        self.assertTrue('Button("Retry"){state.retryStorageItemsPage()}' in view,
                      "Retry must use the failed request")
        state = compact((UI / "AppState.swift").read_text())
        retry = state.partition("funcretryStorageItemsPage(){")[2].partition("func")[0]
        self.assertIn("letpager=currentStorageItemsPager", retry)
        self.assertIn("letrequest=pager.request", retry)
        self.assertIn("pager.load(request)", retry)

    def test_regressions(self):
        for sample in ("@State var searchText = \"\"", "if !browse.query.isEmpty {}", "$browse.searchText"):
            with self.assertRaisesRegex(AssertionError, "child views"):
                check_parent(sample)
        for sample in ("filteredItems(from: report)", "browse.localItems(report.items)",
                       "visibleItems: visibleStorageItems(from: report)"):
            with self.assertRaisesRegex(AssertionError, "defer"):
                check_parent(sample)
        with self.assertRaisesRegex(AssertionError, "server page"):
            check_parent("state.storageItemsPageError")
