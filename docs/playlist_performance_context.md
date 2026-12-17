# IPTV DRM Stream Player (`org.drm.player` v2.9.5) — Home & Playlist Performance Architecture Context

> **Source Artifact**: `c:\Users\Sheikh Shariar Nehal\Downloads\app-x86-release.apk`
> **Package**: `org.drm.player` (`versionName: 2.9.5`, `versionCode: 4000114`, `minSdk: 26`, `targetSdk: 36`, `compileSdk: 37`)
> **Inspection Scope**: REA container/native inspection (`open_binary`, `inspect_artifact`, `identify_flutter_build`, `inspect_native_exports`) + direct DEX bytecode & resource verification (`classes.dex`, `classes2.dex`, 14,076 classes). *(Note: `REA_JADX_MCP_JAR` was unavailable in the local environment, so method bodies and constants were verified directly from `dexdump` disassembly and `aapt2`.)*

---

## 1. App Stack & Native Footprint

| Layer | Observed Implementation |
|---|---|
| **UI Toolkit** | Native Android Views + ViewBinding (`9.4.1`) + `RecyclerView` (`1.3.2`) + `ViewPager2` (`1.1.0-beta02`) + Material Components (`1.14.0`) + `SwipeRefreshLayout` (`1.2.0`) |
| **Persistence** | Room (`2.8.5`) / SQLite (`2.6.2`) (`bookmark_database`) + `DataStore` (`1.1.7`) + `SharedPreferences` |
| **Async / Concurrency** | Kotlin Coroutines (`1.10.2`), WorkManager (`2.12.0`), custom Telegram-style `Looper`/`Handler` `DispatchQueue` threads |
| **Networking / Images / JSON** | OkHttp3 (singleton `UnsafeOkHttpClient` with DoH & redirect handling), Glide (`BackupImageView`), Gson + streaming `JsonWriter` / `android.util.JsonReader` |
| **AOT Warmup** | `androidx.profileinstaller:1.4.0` + `assets/dexopt/baseline.prof` (5,038 bytes) & `assets/dexopt/baseline.profm` (709 bytes) |
| **Native (`libdrmplayer.so`)** | Only 3 JNI exports (`NativeUtils.open`, `clear`, `stringFromJNI`). **100% of playlist fetching, parsing, caching, and UI rendering is pure Kotlin/JVM.** |

---

## 2. Home Playlist Architecture & Why It Is So Smooth

### 2.1 Container Navigation (`LaunchActivity`)
`org.drm.player.ui.LaunchActivity` hosts 3 tabs inside `ViewPager2` backed by `ViewPagerStateAdapter` synced with `BottomNavigationView` / `NavigationRailView`:
- **Tab 0 (`Lx/iiLi1I1;`)**: Bookmarks (`BookmarkCategoryPagerAdapter` + `TabLayoutMediator`)
- **Tab 1 (`Lx/iLLlLIlILLIll;`)**: **Home Playlists**
- **Tab 2 (`Lx/iiL1IiliI1li;`)**: Local Media

`ViewPager2.setUserInputEnabled(false)` is explicitly set on `LaunchActivity`, preventing horizontal swipe gesture conflicts with vertical scrolling, drag-to-reorder, and swipe gestures inside each tab.

### 2.2 Reactive SQLite / Room Pipeline
```text
AppDatabase ("bookmark_database")
  ├─ Single-thread queryExecutor (Executors.newSingleThreadExecutor())
  └─ playlist_table
       ├─ index_playlist_table_position ON playlist_table(position)
       └─ index_playlist_table_type     ON playlist_table(type)
            │
            ▼ (Room LiveData<List<MediaPlayListEntity>>)
MediaPlayListViewModel
  ├─ searchQuery (MutableLiveData("")) ──► distinctUntilChanged()
  └─ switchMap (MediatorLiveData) ──► observes DB query only when filter changes
            │
            ▼
Home Fragment (Lx/iLLlLIlILLIll;) ──► Adapter.submitList(...)
```

**Why this avoids jank:**
1. **Indexed queries**: `position` and `type` have explicit SQLite B-tree indexes so sorting/filtering never triggers full table scans.
2. **Serialized DB writes/reads**: `AppDatabase` uses `Executors.newSingleThreadExecutor()` as its Room `queryExecutor`, avoiding SQLite lock contention across concurrent UI observers.
3. **Zero redundant emissions**: `searchQuery` passes through `distinctUntilChanged()` before `switchMap`, and Room pushes incremental `LiveData` updates automatically—no manual polling or full reloads after inserts/deletes/reorders.
4. **Deferred maintenance**: `MediaPlayListViewModel.startMigrationDatabase()` and `runCleanupIfNeeded(720)` run asynchronously without blocking first paint.

### 2.3 Home List Rendering & Zero-Jank UI Techniques
Implemented in `Lx/iLLlLIlILLIll;`, adapter `Lx/i11ILIi11illL;`, and base diff adapter `Lx/IIl1L11l1lLI;`:

| Optimization | Exact Mechanism |
|---|---|
| **Adaptive Grid** | `GridLayoutManager` computes span count dynamically from screen width (`AndroidUtilities.iLlll1lIIL(context)`). |
| **Granular `DiffUtil` Updates** | `Lx/IIl1L11l1lLI;.submitList` computes `DiffUtil.calculateDiff` via `Lx/iLL1I1iLiL;` comparing `MediaPlayListEntity.id` (`areItemsTheSame`) and content fields (`title`, `value`, `date`, `type`, `size`, `headerPlayList_json`, `m3u8Entry_json`, `deeplink_json`, `xtream_json`, `data_json`). Empty-state transitions (`VIEW_TYPE_EMPTY`) dispatch targeted `notifyItemInserted`/`Removed`/`Changed`—never `notifyDataSetChanged()`. |
| **Zero Network Images on Home Cards (`AvatarsImageView`)** | Every playlist card draws a procedural colored circle + 1–2 letter initials directly via `Canvas.drawText` using a cached `TextPaint` and 13-color static palette (`Il1LLLiiILiL1`). Zero Glide loads, zero bitmap decoding, zero network/disk waits while scrolling Home. |
| **Entity-Level JSON Memoization** | `MediaPlayListEntity` caches `cachedDeeplink` (`ShortLinkEntity`) and `cachedExpired` (`Boolean`) on the entity instance, so `onBindDataViewHolder` parses `deeplink_json` at most once per item instead of on every scroll bind. |
| **Off-Main-Thread EPG Badge Check** | `onBindDataViewHolder` dispatches `EpgRepository.hasEpgForPlaylist(id)` on `Dispatchers.IO` (`Lx/iiilill1iLI1l;`) and switches back to `Dispatchers.Main` to update only the badge indicator. |
| **Single-Transaction Drag Reorder** | `ItemTouchHelper` updates visual item positions smoothly in-place and persists the new order in a single Room `@Transaction` (`updateAllPositions`). |

---

## 3. Inside Any Playlist Page (`ViewPlaylistActivity`) — Fetch, Cache, Parse & Display

`org.drm.player.ui.ViewPlaylistActivity` handles **4 input types** (`TYPE_PLAYLIST` remote M3U/M3U8/JSON/Xtream, `TYPE_FILE` local file, `TYPE_STALKER` Stalker Portal, `TYPE_XTREAM`) and normalizes **all of them** into a single cached `ArrayList<M3U8Entry>` + `ArrayList<GroupedM3U8Entry>` pipeline.

### 3.1 End-to-End Loading & 24-Hour Disk Cache Flow
```text
ViewPlaylistActivity.onCreate()
  │
  ├─► Cache check (Il1iIlL1L / II1LlI1i / i1i1I11iii1)
  │     Criteria: cachePref == true && cache.exists() && cache.length() > 1024
  │               && (now - cache.lastModified() < 86,400,000 ms [24h])
  │               (Local files also check: cache.lastModified() >= source.lastModified())
  │
  ├──[CACHE HIT]──► I1IIilIii1l() ──► Lx/i1i1liL1; on Dispatchers.IO
  │                    ├─ M3U8Utils.readJsonFile(cache.json)  [skips network & regex]
  │                    ├─ (If corrupt/empty: delete .json & fall back to download)
  │                    └─ Filter valid entries ─► mapEpgToEntries() ─► group ─► UI
  │
  └──[CACHE MISS / FORCE REFRESH]──► IiLlLiL() / Lx/illlllLlL1I1l; on Dispatchers.IO
                       ├─ Remote M3U/JSON: UnsafeOkHttpClient streams to .temp (0..100% progress)
                       ├─ Stalker Portal: fetch genres & channels -> BufferedWriter writes .temp M3U
                       └─ iILlIl1IilI1i(tempFile, cacheJsonFile)
                            ├─ JSON playlist: JsonReader + byte-counting stream -> BufferedWriter
                            ├─ M3U playlist: DispatchQueue thread -> BufferedReader + static Regex
                            │                 -> streams M3U8Entry directly into JsonWriter (.json)
                            └─ Check/Sync EPG -> Read/Filter -> mapEpgToEntries() -> group -> UI
```

### 3.2 Key Fetch & Parse Optimizations
1. **24-Hour Pre-Parsed `.json` Disk Cache (`0x05265c00` ms = 86,400,000 ms)**:
   - Cache files are stored at `<cache_dir>/<playlist_key>.json` with `.temp` staging during download/conversion.
   - Re-opening any playlist within 24 hours **skips HTTP I/O, Stalker API calls, and regex M3U parsing completely**.
   - Local files (`IiiiiI1li`) compare `cache.lastModified() >= source.lastModified()` to invalidate only when the underlying local file actually changes.
   - If reading `.json` fails (`Cache failed:`), the corrupt cache file is deleted and the activity seamlessly falls back to fresh download (`IiLlLiL`).
2. **O(1)-Memory Streaming M3U Parser (`Lx/IILLII1LIiL1;` / `M3U8Utils`)**:
   - Executed on a dedicated Telegram-style background `DispatchQueue` thread (`Lx/i11LLIliL11;.i1lLLiILI`) via `Lx/iliiLLLliL;.iLIIL1IiL1i`.
   - Reads line-by-line via `BufferedReader(FileReader(tempFile))`.
   - Uses **statically pre-compiled `Pattern` instances** initialized once in `<clinit>` (never compiled inside the line loop) to extract `#EXTINF` attributes (`tvg-id`, `tvg-logo`, `group-title`, `tvg-url`, title), `#EXTVLCOPT`, `#KODIPROP`, and `#EXTHTTP`.
   - **Direct disk streaming**: As each `M3U8Entry` completes, it is immediately serialized to `JsonWriter(FileWriter(cacheJsonFile))` via `gson.toJson(entry, M3U8Entry::class.java, writer)`—avoiding simultaneous retention of raw text and an entire intermediate DOM/object tree during parsing.
3. **O(1)-Memory Streaming JSON Converter (`Lx/iliiLLLliL;.iLIIIIilI1ilI`)**:
   - For JSON-formatted playlists, wraps `FileInputStream` in a byte-counting progress stream (`Lx/I11LLlll;`) -> `InputStreamReader` -> `android.util.JsonReader`, streaming normalized entries directly to `BufferedWriter`.
4. **Single-Pass Grouping (`Lx/Il1LI1I1iI;.i1iL1ILlll1lL`)**:
   - Runs off the UI thread after filtering valid entries (`i1lLLiILI`).
   - Uses a `LinkedHashMap<String, MutableList<M3U8Entry>>` keyed by `groupTitle` to preserve original playlist group ordering in a single $O(N)$ pass, optionally sorts groups, and prepends an "All" `GroupedM3U8Entry` at index `0` if enabled.
5. **Bulk O(1) EPG Pre-Mapping (`ViewPlaylistActivity.mapEpgToEntries` + `EpgRepository.getActiveProgrammesMap`)**:
   - **1 SQLite query** (`EpgDao.getAllCurrentlyAiringProgrammesBulk(Date())`) on `Dispatchers.IO` loads all currently airing programmes.
   - Builds one `HashMap<String, EpgProgrammeEntity>` indexed by both normalized `channelId` and `channelName` (`lowercase().replace(" ", "")`).
   - Switches to `Dispatchers.Default` to attach `entry.activeEpg` across all entries in $O(N)$ *before* binding the UI.
   - During scrolling, `M3U8MediationAdapter.setupEpgData` does **zero DB queries**—only an $O(1)$ field read and formats start/stop times using a **static shared `SimpleDateFormat`**.
6. **Singleton `UnsafeOkHttpClient`**:
   - Reuses one shared OkHttp client (15s connect timeout, 25s read/write timeouts, custom 307/308 redirect interceptor, optional DNS-over-HTTPS) so TCP/TLS connection pools are reused across playlist fetches.

---

## 4. Scroll & Rendering Optimization Breakdown (`ViewPlaylistActivity` + `M3U8MediationAdapter`)

Once data is ready, `Lx/Ii11IIiIll;.run()` binds both:
- A category-tabbed `ViewPager2` (`Lx/I1lIIl1L1I1;` + `TabLayoutMediator`)
- And a flat `RecyclerView` (`M3U8MediationAdapter`) for search/un-tabbed mode.

### Why Scrolling & Tab Switching Inside Playlists Feel Instant

| Technique | Verified Detail in Bytecode |
|---|---|
| **Zero-Fragment Category Paging (`Lx/I1lIIl1L1I1;`)** | `ViewPager2` uses a lightweight `RecyclerView.Adapter` (NOT `FragmentStateAdapter`). Each category page is simply a recycled ViewHolder containing a `RecyclerView`—zero `FragmentManager` transactions or Fragment lifecycle overhead across 50+ categories. |
| **Shared `RecycledViewPool` (`IIL11iiiI1`)** | One `RecyclerView.RecycledViewPool` is shared across **all** category `RecyclerView` pages via `setRecycledViewPool(sharedPool)`. `setMaxRecycledViews` is raised from Android's default `5` to **`20`** (`0x14`) for each main view type (`VIEW_TYPE_POSTER`, `VIEW_TYPE_LIST`, `VIEW_TYPE_GRID`). Switching tabs reuses already-inflated ViewHolders immediately with zero XML inflation jank. |
| **Per-Page `RecyclerView` Tuning** | Every category page calls `setHasFixedSize(true)` (skips parent re-layout on item updates) and **`setItemViewCacheSize(20)`** (10x Android's default of `2`, keeping 20 offscreen bound views ready for instant fling-back without re-binding). |
| **Adaptive `GridLayoutManager` + `SpanSizeLookup`** | Dynamically adjusts column count to screen width (`AndroidUtilities.iLIIIIilI1ilI`) and spans empty/ad views across full width (`Lx/iLi1III1IL;`, `Lx/IIl1iiiLi;`). |
| **Material2 FastScroller** | `Lx/ii1IIIl1IIi;.useMd2Style().build()` attaches a draggable fast-scroll thumb for instant jumps through 10,000+ channel playlists. |
| **Exact-Size Glide Decoding (`BackupImageView`)** | Uses `DiskCacheStrategy.ALL` (caches both source & downsampled bitmaps). `onMeasure()` and `onLayout()` dynamically call `requestOptions.override(width, height)` so Glide never decodes full-res logos into oversized bitmaps. `onDetachedFromWindow()` calls `Glide.with(context).clear(this)` to cancel off-screen loads immediately on fast flings. |
| **Lazy Background Search Filter (`Lx/i1iI1LLi;`)** | `M3U8MediationAdapter.getFilter()` runs on `android.widget.Filter`'s background thread using Kotlin lazy sequences (`asSequence().filter { ... }.toList()`), avoiding intermediate list allocations across thousands of entries. |
| **Tag-Guarded Async Bookmark Checks (`Lx/iIiLLiiILiLL;`)** | `bindContent` sets `likeButton.tag = entry.url` and checks bookmark status on `adapterScope` (`SupervisorJob + Dispatchers.Main`), verifying the tag still matches before updating UI—preventing flicker on recycled rows—and cancels cleanly in `adapter.release()`. |
| **Pre-Warmed Native Ad Cache (`Lx/IiLiIll1I;`)** | Native ads are pre-loaded into a `LinkedList` cache (`AdMobNativeAdCache`) so `onBindViewHolder` pops an already-loaded `NativeAd` in $O(1)$ without stalling scroll. |

---

## 5. Observed Trade-offs / Minor Bottlenecks to Avoid in GoPlay

While `org.drm.player` is very fast, bytecode inspection also revealed 3 patterns GoPlay can improve upon:
1. **`notifyDataSetChanged()` on Filter Publish**: `Lx/i1iI1LLi;.publishResults` calls `notifyDataSetChanged()` instead of `DiffUtil` after search filtering.
2. **Whole-Array Gson Read on Cache Hit**: `M3U8Utils.readJsonFile` instantiates `new Gson()` (instead of reusing `GsonHolder.getGson()`) and deserializes the entire JSON array into memory at once—on ultra-large playlists (50k+ channels), streaming `JsonReader` or paged SQLite queries reduces peak RAM.
3. **Per-Item Async Bookmark Query**: `M3U8MediationAdapter` queries bookmark status asynchronously per bound `ViewHolder` instead of pre-loading a `HashSet<String>` of bookmarked URLs in one bulk query (unlike EPG, which it *does* bulk-load into a `HashMap`).

---

## 6. Actionable Translation to GoPlay (Flutter / Android)

| `org.drm.player` Pattern | GoPlay Flutter Equivalent |
|---|---|
| **Home `AvatarsImageView` (zero network/bitmap cost)** | Render playlist cards with procedural `CircleAvatar` + initials (`Text`) and cached metadata—zero `CachedNetworkImage` calls on Home playlist rows. |
| **Home `DiffUtil` + indexed Room `LiveData`** | Keep playlist list in SQLite/indexed store (`position`, `type` indexes), emit immutable snapshots, and key list items with `ValueKey(playlist.id)` so `ListView.builder`/`SliverGrid` only updates changed rows. |
| **`ViewPager2` `setUserInputEnabled(false)`** | Use `NeverScrollableScrollPhysics()` (or `IndexedStack` / bottom-nav switch) on top-level Home tabs so horizontal gestures inside tabs never fight root navigation. |
| **24h `.json` Pre-Parsed Disk Cache + `.temp` atomic write** | Persist parsed channels + pre-grouped categories to a local binary/JSON cache file (write to `.tmp`, rename atomically) with a 24h TTL (`lastModified`) and file-mtime check for local playlists; bypass network + M3U regex on cache hit. |
| **O(1) Streaming M3U Parser on dedicated background thread** | Parse M3U/JSON inside `Isolate.run` / long-lived worker isolate line-by-line with pre-compiled static `RegExp`s; never run M3U parsing on the UI isolate. |
| **O(1) Bulk EPG & Bookmark Pre-Indexing** | Fetch active EPG programmes (`HashMap<String, EpgProgram>`) AND bookmarked URLs (`HashSet<String>`) in **1 bulk query each** before presenting the channel list; perform $O(1)$ map/set lookups during `itemBuilder`. |
| **Shared `RecycledViewPool(20)` + `setItemViewCacheSize(20)`** | Use `SliverFixedExtentList` / `itemExtent` (or `prototypeItem`) + generous `cacheExtent` (e.g., `800–1200` logical px) so Flutter skips variable-height measurement and keeps offscreen rows warm across flings. |
| **Zero-Fragment Category Tabs (`Lx/I1lIIl1L1I1;`)** | Keep category tabs lightweight inside a single `TabBarView` / `PageView.builder` backed by pre-sliced `List<Channel>` references + `PageStorageKey` (avoid heavy nested stateful trees per tab). |
| **`BackupImageView` exact-size decode + detach cancel** | Pass explicit `memCacheWidth` / `memCacheHeight` (scaled by `devicePixelRatio`) to `CachedNetworkImage` / `ResizeImage` so channel logos decode at exact card dimensions rather than full source resolution. |
