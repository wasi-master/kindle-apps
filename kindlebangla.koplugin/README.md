# Kindle Bangla for KOReader

Browse, search and download books from kindlebangla.com inside KOReader.

## Install

Copy the `kindlebangla.koplugin` folder into `koreader/plugins/` on the Kindle, then restart KOReader. Over SSH:

```sh
scp -P 2222 -r kindlebangla.koplugin root@<kindle-ip>:/mnt/us/koreader/plugins/
```

## Use

Open the Search menu (magnifying glass) and pick **Kindle Bangla**. From there you can browse new books, categories and writers, or search. Tap a book to see its description, then tap Download. Plain book files are offered for download; archives are offered only when a folder has no plain book file, and are unpacked after download, keeping the most preferred book file inside. When more than one candidate file remains, the plugin asks which you want; a single candidate downloads directly.

Book lists show as a grid of covers, 4 across in portrait (6 in landscape). Categories and writers show as dense grids of name tiles. Tap a tile to open it; swipe or use the arrows at the bottom to turn pages. A book opens as a full page with its cover (when one is available) and a description you can scroll by swiping. Turn off "Show grids (covers, dense lists)" in the plugin's menu to get plain lists instead; book pages stay full-screen either way.

Books are saved to `Kindle Bangla` under KOReader's home folder (falling back to its data folder if unset) by default. Change this under Kindle Bangla → Download folder.

## Cache

Fetched pages, lists, covers, download links and Drive file lists are kept in `koreader/cache/kindlebangla` (downloaded books go to the download folder): book lists — including the books inside a category or writer — are served fresh for 12 hours, the category index for 7 days, and book pages, download links and Drive file lists for 30 days. Covers do not expire by time; they are kept until you clear the cache (corrupt ones are discarded). Expired page entries are not deleted: when Wi-Fi is off or a request fails, the plugin shows the cached copy even if it has passed its freshness window, so pages you've already opened can be browsed offline.

While you browse, a background process preloads ahead of you: covers for the current and next screens, the book pages behind them, the next two pages of results, and for the categories and writers on screen, their first pages of books and the covers of each one's first page. It never calls the site's download link, so download counts stay honest. "Clear cache" in the plugin's menu deletes the whole cache; books in your download folder are not touched.

## How it works

The site has no API, so `kbapi.lua` reads its HTML pages. A book's download link usually redirects to a public Google Drive folder (a direct file link is also handled). The plugin reads that folder's file list — or uses the direct file — prefers plain book files over archives, and downloads the chosen file from Drive; archives are unpacked after download. If the site's layout or Drive's endpoints change, the parsing functions in `kbapi.lua` are the place to fix.
