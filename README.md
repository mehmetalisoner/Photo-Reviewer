# Photo Review

A local Mac app for finding screenshots, school notes and memes, reviewing the results, and collecting selected photos in a new Apple Photos album. Requires macOS 14 or later.

![Photo Review landing page showing the quick searches and options for connecting a Photos library](docs/images/landing-page.png)

## Start

Run `./build.sh` (see **Build and verify** below), then unzip **build/Photo Review.zip** and open **Photo Review.app**. Choose Photos access inside the app. For iCloud Photos, use the Mac’s synced System Photo Library. The app searches accessible, non-hidden still-image assets, including Live Photos. The Photos library stays untouched until you confirm an album name and selection.

## Optional RTX 5090 worker

Open **Connect to GPU PC…** in the sidebar. **Save PC worker installer…** exports the Windows/Linux worker and setup instructions. The Mac uses key-based SSH over your LAN or a Tailscale route and reports measured upload throughput. Choose **Google SigLIP 2 Base 384** to index or upgrade eligible photos on the PC or **Qwen3-VL-Reranker-2B** for a second pass on the top 50 visual results. Each choice downloads only its weights on the PC. [PC setup, model behavior and transfer timing](PhotoReviewWorker/README.md)

## Choose Photos access

Choose **Limited access · Choose photos…** to open the macOS Photos picker and select images. Photo Review can analyze them without requesting full-library permission. It keeps local previews up to 1600 pixels and a separate index for this collection. Use **Photo access…** in the sidebar to replace or clear the selection. Replacing the selection also replaces its previews and analysis cache. Cancelling the picker keeps the current collection. Switching to the full library clears the chosen previews and their index.

The app uses capture dates and screenshot metadata when available. A picker export can omit these details. Photos without a capture date are eligible for an unrestricted batch and excluded from date-limited batches. Creating an album of the existing originals requires PhotoKit library permission and resolvable original identifiers. The album dialog explains this before you confirm. Granting album permission keeps the chosen-photo scope in effect until you switch it.

## Visual search

Visual search is the default. Type a description such as **handwritten equations on lined paper before 2022**, **a classroom whiteboard full of diagrams**, or **a cat sleeping on a couch**. Photo Review runs Google SigLIP 2 Base locally using its paired, quantized image and text encoders. The model and tokenizer are included in the app. Photos are fetched through PhotoKit and inference runs on your Mac.

Opening a filter or submitting a search ranks saved embeddings. Choose **Analyze eligible photos** to encode new or changed images within the current date filters and save their normalized 768-value vectors in SQLite. Searches show the closest 100 candidates ranked by cosine similarity. **Show next 100** reveals more. Ranking is relative to the photos indexed so far. Review the candidates before creating an album. Use **Pause analysis** in the sidebar and **Analyze eligible photos** to resume the remaining work. iCloud-only photos need the existing download option.

**School notes** compares four descriptions covering handwritten notebook pages, classroom boards, projected slides, and course screenshots. **Memes** uses two caption/reaction-image descriptions. You can also type a more specific description. A single visual description can have a date qualifier, editable in its filter. Screenshot metadata queries and compound category queries use the existing structured search. Choose **Category filters** for the original Vision OCR, classification and example-image workflow.

## Category search and review

- **Find screenshots before 2022** uses screenshot metadata and the capture date. No recognition index is required.
- **Show me school notes from before September 2020, plus all screenshots and memes** applies the cutoff to school notes. A newer screenshot can still match the screenshots row.
- **Find screenshots older than 6 months** resolves the cutoff on the day you run the search.
- **Find school notes from last year** uses the previous calendar year in your local time zone.

The app interprets common English phrases for these three categories locally. Use “plus” to separate categories with different date scopes. A bare “old” or an ambiguous shared cutoff asks for clarification. Click a filter to edit its start or exclusive end date. Before 2022 means before January 1, 2022. After 2022 starts January 1, 2023. An image matching multiple filters appears once with its reasons.

Use **+** beside **Quick searches** to define a shortcut, or **+ Save quick search** below **Search** to save the current phrase. You can give it a sidebar name. The active quick search has a highlighted row and a checkmark. The shortcut remembers the search method and any edited date filters. Relative dates in the phrase are evaluated when you reopen it. Right-click a saved shortcut and choose **Edit quick search…** to change its sidebar name, phrase or search method, or **Delete quick search** to remove it. Renaming preserves edited date filters. A changed phrase or method uses the dates from the revised search.

Click a thumbnail to select it. Hold **Shift** and press an arrow key to extend the selection in display order. Reverse direction to shrink it. Up and Down move one row at a time. **Expand view** gives the photos more room and keeps the selection count and **Create review album…** action at the bottom. Press **Escape** to leave expanded view. **Clear selection** appears when any photos are selected. Use the **Hover previews** toggle in the bottom bar to enable or disable enlargement in either view. This preference is remembered across launches. Move off its thumbnail to shrink it back, or double-click the image (or use its expand button) to inspect it. Choose **2×** or **3×** and scroll to read small details. Press Escape to return to the grid. Limited-access photos use the preview saved when you chose them. **Select all** selects the current matches. **Create review album** takes a snapshot of the selection and asks for a new name. Photos commits album creation and membership together. Changed or missing photos and existing album names require another review. If a save was interrupted, check Photos for the named album before retrying. You can open that album in Photos for any subsequent cleanup.

## Analyze school notes and memes

In **Category filters**, select **School notes** or **Memes** to review saved matches, then click **Analyze eligible photos** to run Apple Vision. The app checks unindexed photos inside the relevant date filters and shows partial matches as it works. You can pause, enable iCloud downloads if needed, and choose **Analyze eligible photos**. Completed images are reused in later searches. The sidebar’s **Analyze categories…** action opens the same options for school-note and meme recognition across the accessible collection.

Apple Vision supplies OCR, image labels and optional visual comparison. Note candidates use academic wording, page and classroom cues, and slide layout. Meme candidates use caption layout, common English meme phrases and captioned illustrations. The wording rules favor English. Poor handwriting, unlabeled boards and image-only memes can be missed. Open **Visual examples** to choose one representative image file for either category. The app saves its feature print and uses it for similarity matching. Replacing an example makes previous analysis eligible for another pass.

Image processing happens on the Mac. The app stores asset identifiers, modification dates and match reasons in Application Support/Photo Review. Original photos and recognized text are not copied into the index. **Allow iCloud downloads** lets Photos fetch images for previews and analysis. Items unavailable locally without that option stay eligible for retry.

## Batch size, date range, and sorting

Choose **Analyze eligible photos…** for the current search or **Analyze categories…** in the sidebar. Both actions open batch settings. Set either or both capture-date boundaries, optionally enter a positive maximum photo count, and review the number available before choosing **Start analysis**. The end date includes the whole local calendar day. These controls narrow the active access scope and, for a search batch, its existing date rules. Previously analyzed photos are skipped. A count limit processes the newest eligible images first.

Use **Sort** above the results to choose **Best match**, **Newest first**, or **Oldest first**. Best match uses cosine similarity for visual descriptions. For category results it counts supporting recognition signals from matching rules. Older category records retain one signal per matched category. Missing dates appear last in chronological sorts. Sorting the whole result set preserves your selection and each visual result’s similarity rank. Search results can include saved matches from earlier batches.

## Source map

To follow one photo through recognition, start with the model-specific encoder, then follow its result into storage and review.

| File or component | Responsibility |
| --- | --- |
| [GPUWorker.swift](Sources/GPUWorker.swift) and [worker.py](PhotoReviewWorker/worker.py) | Connect through SSH, measure throughput, prepare the selected PC model, and exchange metadata-free JPEG previews for embeddings or relevance scores. |
| [Semantic.swift](Sources/Semantic.swift) | Prepares 224 × 224 RGB images for SigLIP 2, encodes descriptions, and scores packed rows in batches with Accelerate using the matching 224- or 384-model text encoder. |
| [Encoder.cpp](Native/Encoder.cpp) and [Encoder.h](Native/Encoder.h) | Run the paired SigLIP 2 image and text models with ONNX Runtime, tokenize text with SentencePiece, and return normalized vectors to Swift through the C interface. |
| [Recognition.swift](Sources/Recognition.swift) | Runs Apple Vision OCR and image classification, derives school-note and meme reasons, and reads and writes both category results and SigLIP vectors in SQLite. |
| [VisualExamples.swift](Sources/VisualExamples.swift) | Creates and compares Apple Vision feature prints for user-supplied category examples. |
| [Analysis.swift](Sources/Analysis.swift) | Schedules a bounded group of background photo workers and defines the batch progress snapshot displayed by the sidebar. |
| [Model.swift](Sources/Model.swift) | Coordinates permission and library changes, cached search, explicit analysis, result ranking, selection, and album creation. |
| [PickedPhotos.swift](Sources/PickedPhotos.swift) | Presents Apple’s photo picker and manages selected previews, capture metadata, and the collection-specific index directory. |
| [Library.swift](Sources/Library.swift) | Reads PhotoKit metadata and previews, handles iCloud availability and cancellation, and commits the selected photos to a new album. |
| [QuickSearch.swift](Sources/QuickSearch.swift) | Defines saved shortcuts and the form shared by both add buttons. |
| [Search.swift](Sources/Search.swift) | Parses visual descriptions and category queries and resolves per-category date boundaries. |
| [Preview.swift](Sources/Preview.swift) | Positions and animates the hover preview from the thumbnail and displays the zoomable photo inspector. |
| [PhotoGrid.swift](Sources/PhotoGrid.swift) and [GridSelection.swift](Sources/GridSelection.swift) | Display the photo grid, handle focused arrow keys, and extend or shrink selections in the displayed order. |
| [App.swift](Sources/App.swift) | Defines the SwiftUI window, filters, results grid, progress display, photo preview, and album dialog. |
| [prepare.sh](Native/prepare.sh) and [Notices.txt](Native/Notices.txt) | Fetch and verify pinned inference dependencies and model weights and document their origins and licenses. |
| [build.sh](build.sh), [Info.plist](Info.plist), and [AppIcon.icns](AppIcon.icns) | Build and sign the app, package the models under `Contents/Resources/SigLIP2`, and supply app metadata, Photos permission text, and the icon. |
| [test.sh](test.sh) and [Checks.swift](Tests/Checks.swift) | Build and run regression checks for query parsing, album validation, manual and concurrent analysis, progress, cache reuse, and optional real-model ranking. |
| [TODO.md](TODO.md) | Tracks deferred project work, including a possible RTX 5090 indexing worker. |

In either batch dialog, **Parallel photos** sets how many images can be in flight at once. Automatic uses half the active CPU count, up to eight workers (four on Macs with 8 GiB of memory or less). You can choose 1–16 explicitly. The app remembers this choice for future batches. More workers can overlap image loading, but throughput also depends on available memory, iCloud, and the recognition model. Completed results are committed individually. The sidebar shows processed photos in the current batch, including unavailable photos, with updates at most four times per second plus a final count. Pausing keeps saved results. Resuming starts a batch containing the remaining photos.

## Build and verify

With the macOS Command Line Tools and CMake installed, run `./build.sh` from this source directory. On a first build, the script downloads checksum-pinned ONNX encoders, tokenizer, SentencePiece and ONNX Runtime. Subsequent builds reuse the cache under build/semantic-deps (override with PHOTO_REVIEW_DEPS). The script produces an ad-hoc signed **build/Photo Review.zip** for the build Mac’s architecture.

Run `./test.sh` for date parsing, scoped matching, album validation, recognition rules and persistent index checks. Run `./test.sh --vision` on a Mac with working Vision services to also exercise OCR, image classification and visual-example matching on a generated lecture slide. Tests use synthetic inputs and temporary files.

To exercise real semantic ranking and cache reuse in the test suite, set PHOTO_REVIEW_TEST_PICTURES to a folder containing the scikit-image astronaut.png and chelsea.png fixtures (name the latter cat.png). The test also generates a synthetic lecture slide and checks that the school-notes query ranks it first.
