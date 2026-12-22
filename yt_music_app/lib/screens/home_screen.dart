import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'dart:async';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import '../models/song.dart';
import '../models/playlist.dart';
import 'playlist_screen.dart';
import '../widgets/song_tile.dart';
import '../widgets/tablet_song_card.dart';
import '../widgets/mini_player.dart';
import '../widgets/app_logo.dart';
import '../widgets/glowing_ring.dart';
import '../services/song_provider.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../utils/playlist_utils.dart';
import '../utils/responsive.dart';
import 'equalizer_screen.dart';
import '../widgets/voice_search_dialog.dart';
import '../main.dart' show audioHandler; // เพื่อ pause/resume เพลงขณะค้นด้วยเสียง
import '../services/update_service.dart';
import '../widgets/update_dialog.dart';
import '../l10n/app_localizations.dart';
import '../widgets/mini_equalizer.dart';
import 'package:google_fonts/google_fonts.dart';
import '../services/api_service.dart';
import '../widgets/coffee_qr_dialog.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _localFilterController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  Timer? _debounce;
  int _selectedIndex = 0;
  bool _initialTabChecked = false;
  String _appVersion = '';
  String _listeningText = ''; // real-time text จาก voice search
  String _localFilterQuery = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scrollController.addListener(_onScroll);
    _loadVersion();
    _checkForUpdates();
    CoffeeQrService.prefetch();
    // 🚀 v82: Prewarm เพลงประวัติการเล่น 4 เพลงแรกทันทีที่เปิดแอป เพื่อให้กดเล่นได้ทันทีแบบ YouTube
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final songProvider = Provider.of<SongProvider>(context, listen: false);
      if (songProvider.history.isNotEmpty) {
        final topIds = songProvider.history
            .take(4)
            .map((s) => s.id)
            .toList();
        ApiService().prewarm(topIds);
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // เมื่อกลับมาจากหน้าตั้งค่าสิทธิ์ (เช่น All Files Access สำหรับ USB) → รีเฟรชและสแกน USB ใหม่ทันที
    if (state == AppLifecycleState.resumed && mounted) {
      final songProvider = Provider.of<SongProvider>(context, listen: false);
      songProvider.refreshUsbVolumes().then((_) {
        final selected = songProvider.selectedUsbVolume;
        if (selected != null && mounted) {
          songProvider.scanUsbVolume(selected, forceRescan: true);
        }
      });
    }
  }

  Future<void> _checkForUpdates() async {
    final updateInfo = await UpdateService.checkForUpdate();
    if (updateInfo != null && mounted) {
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (context) => UpdateDialog(updateInfo: updateInfo),
      );
    }
  }

  Future<void> _loadVersion() async {
    final info = await PackageInfo.fromPlatform();
    setState(() {
      _appVersion = '${info.version} ${info.buildNumber}';
    });
  }

  Future<void> _showChangelog() async {
    try {
      final content = await rootBundle.loadString('assets/changelog.txt');
      if (!mounted) return;
      showDialog(
        context: context,
        builder: (context) {
          final l10n = AppLocalizations.of(context)!;
          return AlertDialog(
            backgroundColor: const Color(0xFF1A1A1A),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
            title: Text(
              l10n.changelog,
              style: const TextStyle(color: Colors.white, fontSize: 18),
            ),
            content: SizedBox(
              width: double.maxFinite,
              child: SingleChildScrollView(
                child: Text(
                  content,
                  style: const TextStyle(
                    color: Color(0xFFCCCCCC),
                    fontSize: 13,
                    height: 1.7,
                  ),
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(
                  l10n.close,
                  style: const TextStyle(color: Color(0xFFF15A24)),
                ),
              ),
            ],
          );
        },
      );
    } catch (e) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(l10n.cannotLoadChangelog)));
    }
  }

  void _onScroll() {
    // โหลดข้อมูลเพิ่มเฉพาะในหน้าค้นหา (index 0)
    if (_selectedIndex == 0) {
      if (_scrollController.position.pixels >=
          _scrollController.position.maxScrollExtent - 200) {
        final songProvider = Provider.of<SongProvider>(context, listen: false);
        if (songProvider.searchResults.isNotEmpty) {
          songProvider.searchMore();
        }
      }
    }
  }

  void _onItemTapped(int index) {
    setState(() {
      _selectedIndex = index;
    });
    final songProvider = Provider.of<SongProvider>(context, listen: false);
    // เมื่อกลับมาหน้าแรก (tab 0) ให้ล้างผลค้นหาเก่าออก
    // แสดงเฉพาะ history (เพลงที่กดเล่น) เท่านั้น
    if (index == 0) {
      if (songProvider.searchResults.isNotEmpty) {
        _searchController.clear();
        songProvider.clearSearch();
      }
    } else if (index == 2) {
      // เมื่อเปิดแท็บไฟล์เพลง ให้ตรวจจับ USB ที่เสียบอยู่ล่าสุดทันที
      songProvider.refreshUsbVolumes();
    }
  }

  /// เปิดหน้าค้นหาด้วยเสียงแบบ YouTube (1 คลิก → พูด → ค้นหาเพลงทันที)
  Future<void> _openVoiceSearch() async {
    // Pause เพลงก่อนเปิด mic เพื่อไม่ให้เสียงเพลงรบกวน (สำคัญมากบน head unit)
    final wasPlaying = audioHandler?.playbackState.value.playing ?? false;
    if (wasPlaying) {
      await audioHandler?.pause();
      // รอให้ Audio HAL ของจอรถยนต์ปล่อย audio channel เรียบร้อยก่อนเปิดไมค์
      await Future.delayed(const Duration(milliseconds: 220));
    }
    if (!mounted) return;
    final result = await showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Voice Search',
      barrierColor: Colors.black87,
      transitionDuration: const Duration(milliseconds: 220),
      pageBuilder: (context, _, _) => VoiceSearchDialog(
        initialLocale: Localizations.localeOf(context).toString(),
      ),
      transitionBuilder: (context, animation, _, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.06),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
    );
    if (!mounted) return;
    if (result != null && result.trim().isNotEmpty) {
      if (_selectedIndex != 0) {
        setState(() => _selectedIndex = 0);
      }
      _performSearch(result.trim());
    } else if (wasPlaying) {
      // Resume เพลงหลังปิด dialog หากไม่ได้ค้นหาใหม่
      audioHandler?.play();
    }
  }

  /// ปุ่มไมค์ทรงกลมแบบ YouTube (กดแล้วพูดค้นหาได้เลย)
  Widget _buildYouTubeMicButton({double size = 46}) {
    final l10n = AppLocalizations.of(context)!;
    return Tooltip(
      message: l10n.voiceSearchTooltip,
      child: Material(
        color: const Color(0xFF1F1F1F),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          splashColor: const Color(0xFFFF0000).withValues(alpha: 0.25),
          onTap: _openVoiceSearch,
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.12),
                width: 1,
              ),
            ),
            child: Icon(
              Icons.mic_rounded,
              color: Colors.white,
              size: size * 0.48,
            ),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.dispose();
    _debounce?.cancel();
    _searchController.dispose();
    _localFilterController.dispose();
    super.dispose();
  }

  void _onSearchChanged(String query) {
    if (_debounce?.isActive ?? false) _debounce!.cancel();

    // Fetch suggestions more quickly (500ms)
    _debounce = Timer(const Duration(milliseconds: 500), () {
      if (query.isNotEmpty) {
        Provider.of<SongProvider>(
          context,
          listen: false,
        ).fetchSuggestions(query);
      } else {
        Provider.of<SongProvider>(context, listen: false).clearSuggestions();
      }
    });

    // Actual search still takes 1000ms if you stop typing
    // (or we can let user press Enter/Search button)
    // For now, let's keep it as is or improve it.
  }

  void _performSearch(String query) {
    if (query.isEmpty) return;
    _debounce?.cancel();
    _searchController.text = query;
    _searchController.selection = TextSelection.fromPosition(
      TextPosition(offset: query.length),
    );
    Provider.of<SongProvider>(context, listen: false).search(query);
    // Hide keyboard and suggestions
    FocusScope.of(context).unfocus();
    Provider.of<SongProvider>(context, listen: false).clearSuggestions();
  }

  @override
  Widget build(BuildContext context) {
    final songProvider = Provider.of<SongProvider>(context);

    // หน้าแรกถ้ายังไม่มี history ให้แสดง tab Explore แทน เพื่อ user จะได้ไม่งง
    if (!_initialTabChecked && songProvider.isHistoryLoaded) {
      _initialTabChecked = true;
      if (songProvider.history.isEmpty) {
        _selectedIndex = 1; // แสดง tab Explore (index 1)
      }
    }

    if (Responsive.useNavigationRail(context)) {
      return _buildTabletLayout(songProvider);
    }
    return _buildPhoneLayout(songProvider);
  }

  // ──────────────────────────────────────────────
  //  TABLET LAYOUT — Same nav as phone, tablet grids
  // ──────────────────────────────────────────────
  Widget _buildTabletLayout(SongProvider songProvider) {
    final results = songProvider.searchResults;
    return Scaffold(
      backgroundColor: Colors.black,
      body: CustomScrollView(
        controller: _scrollController,
        slivers: [
          _buildSliverAppBar(),
          _buildSliverContent(songProvider, results),
          ..._buildSliverList(songProvider, results),
          if (_selectedIndex == 0 && songProvider.isFetchingMore)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  child: CircularProgressIndicator(
                    color: Color(0xFFF15A24),
                    strokeWidth: 2,
                  ),
                ),
              ),
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 120)),
        ],
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [const MiniPlayer(), _buildBottomNav()],
      ),
    );
  }

  // ──────────────────────────────────────────────
  //  PHONE LAYOUT (original)
  // ──────────────────────────────────────────────
  Widget _buildPhoneLayout(SongProvider songProvider) {
    final results = songProvider.searchResults;
    return Scaffold(
      backgroundColor: Colors.black,
      body: CustomScrollView(
        controller: _scrollController,
        slivers: [
          _buildSliverAppBar(),
          _buildSliverContent(songProvider, results),
          ..._buildSliverList(songProvider, results),
          if (_selectedIndex == 0 && songProvider.isFetchingMore)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(
                  child: CircularProgressIndicator(
                    color: Color(0xFFF15A24),
                    strokeWidth: 2,
                  ),
                ),
              ),
            ),
          const SliverToBoxAdapter(child: SizedBox(height: 120)),
        ],
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [const MiniPlayer(), _buildBottomNav()],
      ),
    );
  }

  SliverAppBar _buildSliverAppBar() {
    final isTablet = Responsive.isTablet(context);
    final l10n = AppLocalizations.of(context)!;
    return SliverAppBar(
      expandedHeight: 0,
      floating: true,
      pinned: true,
      backgroundColor: Colors.black,
      surfaceTintColor: Colors.transparent,
      titleSpacing: isTablet ? 24 : null,
      title: Row(
        children: [
          PopupMenuButton<String>(
            offset: const Offset(0, 40),
            color: const Color(0xFF1E1E1E),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            icon: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const AppLogo(size: 28, showText: false),
                const SizedBox(width: 8),
                ShaderMask(
                  shaderCallback: (bounds) => const LinearGradient(
                    colors: [Color(0xFFFF9800), Color(0xFFFF5722)],
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                  ).createShader(bounds),
                  child: Text(
                    'MPLAY',
                    style: GoogleFonts.russoOne(
                      fontSize: 22,
                      fontWeight: FontWeight.w400,
                      letterSpacing: 1.5,
                      color: Colors.white,
                    ),
                  ),
                ),
              ],
            ),
            onSelected: (value) {
              if (value == 'changelog') {
                _showChangelog();
              }
            },
            itemBuilder: (context) => [
              PopupMenuItem<String>(
                value: 'changelog',
                child: Row(
                  children: [
                    const Icon(
                      Icons.history_edu_rounded,
                      color: Color(0xFFF15A24),
                      size: 20,
                    ),
                    const SizedBox(width: 12),
                    Text(
                      l10n.changelog,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                    ),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                enabled: false,
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Text(
                  _appVersion.isNotEmpty ? ' $_appVersion' : 'Version ...',
                  style: const TextStyle(
                    color: Color(0xFF555555),
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ),
          if (isTablet && _selectedIndex == 0)
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 500),
                  child: _buildTabletAppBarSearchBar(),
                ),
              ),
            )
          else if (isTablet)
            const Spacer(),
        ],
      ),
      actions: [
        if (_selectedIndex != 0)
          IconButton(
            icon: const Icon(
              Icons.mic_rounded,
              color: Colors.white,
              size: 22,
            ),
            tooltip: l10n.voiceSearchTooltip,
            onPressed: _openVoiceSearch,
          ),
        IconButton(
          icon: const Icon(
            Icons.local_cafe_rounded,
            color: Color(0xFFFF8A1E),
            size: 20,
          ),
          tooltip: 'Coffee',
          onPressed: () => CoffeeQrDialog.show(context),
        ),
        IconButton(
          icon: const Icon(
            Icons.tune_rounded,
            color: Color(0xFF777777),
            size: 22,
          ),
          onPressed: () {
            Navigator.push(
              context,
              MaterialPageRoute(builder: (context) => const EqualizerScreen()),
            );
          },
        ),
        if (isTablet) const SizedBox(width: 12),
      ],
    );
  }

  Widget _buildSearchBar() {
    final isTablet = Responsive.isTablet(context);
    final l10n = AppLocalizations.of(context)!;
    final barHeight = isTablet ? 54.0 : 48.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Container(
                height: barHeight,
                decoration: BoxDecoration(
                  color: const Color(0xFF141414),
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: const Color(0xFF262626), width: 1),
                  boxShadow: isTablet
                      ? [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: 0.3),
                            blurRadius: 20,
                            offset: const Offset(0, 10),
                          ),
                        ]
                      : null,
                ),
                child: Center(
                  child: TextField(
                    controller: _searchController,
                    onChanged: _onSearchChanged,
                    onSubmitted: _performSearch,
                    textInputAction: TextInputAction.search,
                    textAlignVertical: TextAlignVertical.center,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: isTablet ? 15 : 14,
                      letterSpacing: 0.2,
                    ),
                    decoration: InputDecoration(
                      hintText: l10n.searchHint,
                      isDense: true,
                      hintStyle: TextStyle(
                        color: const Color(0xFF666666),
                        fontSize: isTablet ? 15 : 14,
                      ),
                      prefixIcon: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        child: Icon(
                          Icons.search_rounded,
                          color: const Color(0xFFF15A24),
                          size: isTablet ? 24 : 21,
                        ),
                      ),
                      prefixIconConstraints: const BoxConstraints(minWidth: 40),
                      suffixIcon: ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _searchController,
                        builder: (context, value, child) {
                          return value.text.isNotEmpty
                              ? IconButton(
                                  icon: const Icon(
                                    Icons.clear_rounded,
                                    color: Color(0xFF888888),
                                    size: 20,
                                  ),
                                  onPressed: () {
                                    _searchController.clear();
                                    _onSearchChanged('');
                                    setState(() => _listeningText = '');
                                  },
                                )
                              : const SizedBox.shrink();
                        },
                      ),
                      suffixIconConstraints: const BoxConstraints(
                        minWidth: 36,
                        minHeight: 36,
                      ),
                      filled: true,
                      fillColor: Colors.transparent,
                      contentPadding: EdgeInsets.zero,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(24),
                        borderSide: const BorderSide(
                          color: Color(0xFFF15A24),
                          width: 1.5,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            _buildYouTubeMicButton(size: barHeight),
          ],
        ),
        // 🔍 Search Suggestions
        Consumer<SongProvider>(
          builder: (context, provider, child) {
            return _buildSuggestionsBlock(provider);
          },
        ),
        // Real-time voice text hint
        _buildListeningTextBlock(),
      ],
    );
  }

  Widget _buildSuggestionsBlock(SongProvider provider) {
    if (provider.suggestions.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 4, bottom: 16),
      decoration: BoxDecoration(
        color: const Color(0xFF1A1A1A),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF222222)),
      ),
      child: ListView.separated(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        padding: EdgeInsets.zero,
        itemCount: provider.suggestions.length.clamp(0, 8),
        separatorBuilder: (context, index) => Divider(
          color: Colors.white.withValues(alpha: 0.05),
          height: 1,
          indent: 12,
          endIndent: 12,
        ),
        itemBuilder: (context, index) {
          final suggestion = provider.suggestions[index];
          return ListTile(
            dense: true,
            leading: const Icon(
              Icons.history_rounded,
              color: Color(0xFF555555),
              size: 18,
            ),
            title: Text(
              suggestion,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 13,
              ),
            ),
            trailing: const Icon(
              Icons.north_west_rounded,
              color: Color(0xFF444444),
              size: 16,
            ),
            onTap: () => _performSearch(suggestion),
          );
        },
      ),
    );
  }

  Widget _buildListeningTextBlock() {
    if (_listeningText.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 6, bottom: 16),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF1A0D00),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: const Color(0xFFF15A24).withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.mic_rounded,
            color: Color(0xFFF15A24),
            size: 14,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _listeningText,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTabletAppBarSearchBar() {
    final l10n = AppLocalizations.of(context)!;
    return Row(
      children: [
        Expanded(
          child: Container(
            height: 46,
            decoration: BoxDecoration(
              color: const Color(0xFF161616),
              borderRadius: BorderRadius.circular(24),
              border: Border.all(color: const Color(0xFF282828), width: 1.2),
            ),
            child: Row(
              children: [
                const SizedBox(width: 16),
                const Icon(
                  Icons.search_rounded,
                  color: Color(0xFFF15A24),
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: TextField(
                    controller: _searchController,
                    onChanged: _onSearchChanged,
                    onSubmitted: _performSearch,
                    textInputAction: TextInputAction.search,
                    textAlignVertical: TextAlignVertical.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      letterSpacing: 0.2,
                    ),
                    decoration: InputDecoration(
                      hintText: l10n.searchHint,
                      hintStyle: const TextStyle(
                        color: Color(0xFF666666),
                        fontSize: 14,
                      ),
                      isDense: true,
                      contentPadding: EdgeInsets.zero,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                    ),
                  ),
                ),
                ValueListenableBuilder<TextEditingValue>(
                  valueListenable: _searchController,
                  builder: (context, value, child) {
                    return value.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(
                              Icons.clear_rounded,
                              color: Color(0xFF777777),
                              size: 20,
                            ),
                            onPressed: () {
                              _searchController.clear();
                              _onSearchChanged('');
                              setState(() => _listeningText = '');
                            },
                          )
                        : const SizedBox.shrink();
                  },
                ),
                const SizedBox(width: 6),
              ],
            ),
          ),
        ),
        const SizedBox(width: 10),
        _buildYouTubeMicButton(size: 46),
      ],
    );
  }

  Widget _buildSliverContent(SongProvider songProvider, List<Song> results) {
    final hPad = Responsive.hPadding(context);
    final l10n = AppLocalizations.of(context)!;
    return SliverToBoxAdapter(
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: Responsive.contentMaxWidth(context),
          ),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 8.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_selectedIndex == 0) ...[
                  if (!Responsive.isTablet(context)) ...[
                    _buildSearchBar(),
                    const SizedBox(height: 20),
                  ] else ...[
                    _buildSuggestionsBlock(songProvider),
                    _buildListeningTextBlock(),
                  ],
                ],
                if (_selectedIndex == 1) ...[_buildExploreTab(songProvider)],
                if (_selectedIndex == 2) ...[_buildLocalMusicTab(songProvider)],
                if (_selectedIndex == 3) ...[
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        l10n.yourLibrary,
                        style: const TextStyle(
                          fontSize: 28,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                        ),
                      ),
                      IconButton(
                        icon: const Icon(
                          Icons.add_rounded,
                          color: Color(0xFFF15A24),
                        ),
                        onPressed: () => PlaylistUtils.showCreatePlaylistDialog(
                          context,
                          songProvider,
                        ),
                      ),
                    ],
                  ),
                  // Library tab: show playlist grid
                  _buildPlaylistGrid(songProvider, results),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _buildSliverList(SongProvider songProvider, List<Song> results) {
    final l10n = AppLocalizations.of(context)!;
    final hPad = Responsive.hPadding(context);
    final maxW = Responsive.contentMaxWidth(context);
    final currentSong = songProvider.currentSong;
    List<Widget> slivers = [];

    // Loading State
    if (_selectedIndex == 0 && songProvider.isLoading) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(
                    color: Color(0xFFF15A24),
                    strokeWidth: 2.5,
                  ),
                  const SizedBox(height: 16),
                  Text(
                    l10n.searching,
                    style: const TextStyle(
                      color: Color(0xFF777777),
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ];
    }

    // Empty Welcome State
    if (_selectedIndex == 0 &&
        results.isEmpty &&
        songProvider.history.isEmpty) {
      return [
        SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
            child: SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  GlowingRing(
                    color: const Color(0xFFF15A24),
                    child: Container(
                      padding: const EdgeInsets.all(28),
                      decoration: const BoxDecoration(
                        color: Color(0xFF0D0D0D),
                        shape: BoxShape.circle,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const AppLogo(size: 60, showText: false),
                          const SizedBox(height: 12),
                          ShaderMask(
                            shaderCallback: (bounds) => const LinearGradient(
                              colors: [Color(0xFFFF9800), Color(0xFFFF5722)],
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                            ).createShader(bounds),
                            child: Text(
                              'MPLAY',
                              style: GoogleFonts.russoOne(
                                fontSize: 34,
                                fontWeight: FontWeight.w400,
                                letterSpacing: 4,
                                color: Colors.white,
                                shadows: [
                                  Shadow(
                                    color: const Color(
                                      0xFFFF5722,
                                    ).withValues(alpha: 0.3),
                                    blurRadius: 10,
                                    offset: const Offset(0, 4),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    l10n.findSongsYouLike,
                    style: const TextStyle(
                      color: Color(0xFF666666),
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    l10n.searchSongsArtistsOrLink,
                    style: const TextStyle(
                      color: Color(0xFF444444),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ];
    }

    // 1. RECENTLY PLAYED SECTION
    if (_selectedIndex == 0 &&
        songProvider.history.isNotEmpty &&
        results.isEmpty) {
      final isTablet = Responsive.isTablet(context);
      final filteredFullHistory = songProvider.history.toList();

      // A. Recently Played header
      slivers.add(
        SliverToBoxAdapter(
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxW),
              child: Padding(
                padding: EdgeInsets.fromLTRB(hPad, 10, hPad, 16),
                child: Row(
                  children: [
                    Icon(
                      Icons.history_rounded,
                      color: const Color(0xFFF15A24),
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        l10n.recentlyPlayed,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w800,
                          color: Colors.white,
                        ),
                      ),
                    ),
                    TextButton(
                      onPressed: () => songProvider.clearHistory(),
                      child: Text(
                        l10n.clear,
                        style: const TextStyle(
                          color: Color(0xFF777777),
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );

      // B. Content — Tablet: TabletSongCard grid 3 columns / Phone: horizontal shelf + list
      if (isTablet) {
        // ─── Tablet: All history as TabletSongCard grid (3 columns) ───
        final columns = Responsive.songListColumnCount(context);
        slivers.add(
          SliverPadding(
            padding: EdgeInsets.symmetric(horizontal: hPad),
            sliver: SliverGrid(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: columns,
                crossAxisSpacing: 16,
                mainAxisSpacing: 16,
                childAspectRatio: 1.22,
              ),
              delegate: SliverChildBuilderDelegate((context, index) {
                final song = filteredFullHistory[index];
                final isFavorite = songProvider.favorites.any(
                  (s) => s.id == song.id,
                );
                return TabletSongCard(
                  song: song,
                  isPlaying: song.id == currentSong?.id,
                  isFavorite: isFavorite,
                  onFavoritePressed: () => songProvider.toggleFavorite(song),
                  onTap: () => songProvider.playSong(
                    song,
                    queue: songProvider.history,
                    index: songProvider.history.indexOf(song),
                  ),
                );
              }, childCount: filteredFullHistory.length),
            ),
          ),
        );
      } else {
        // ─── Phone: horizontal scroll shelf (top 5) ───
        final gridCount = Responsive.historyGridCount(context);
        final topHistory = filteredFullHistory.take(gridCount).toList();
        final remainingHistory = filteredFullHistory.skip(gridCount).toList();

        if (topHistory.isNotEmpty) {
          slivers.add(
            SliverToBoxAdapter(
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxW),
                  child: Column(
                    children: [
                      SizedBox(
                        height: 180,
                        child: ListView.builder(
                          scrollDirection: Axis.horizontal,
                          padding: EdgeInsets.symmetric(horizontal: hPad),
                          itemCount: topHistory.length,
                          itemBuilder: (context, index) {
                            final song = topHistory[index];
                            return GestureDetector(
                              onTap: () => songProvider.playSong(
                                song,
                                queue: songProvider.history,
                                index: songProvider.history.indexWhere(
                                  (s) => s.id == song.id,
                                ),
                              ),
                              onTapDown: (_) {
                                if (!song.isLocal) ApiService().prewarm([song.id]);
                              },
                              child: Container(
                                width: 150,
                                margin: const EdgeInsets.only(right: 16),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Container(
                                      decoration: BoxDecoration(
                                        borderRadius: BorderRadius.circular(16),
                                        boxShadow: [
                                          BoxShadow(
                                            color: Colors.black.withValues(
                                              alpha: 0.4,
                                            ),
                                            blurRadius: 10,
                                            offset: const Offset(0, 4),
                                          ),
                                        ],
                                      ),
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(16),
                                        child: song.isLocal
                                            ? (song.coverArtBytes != null
                                                ? Image.memory(
                                                    song.coverArtBytes!,
                                                    width: 150,
                                                    height: 110,
                                                    fit: BoxFit.cover,
                                                  )
                                                : Container(
                                                    width: 150,
                                                    height: 110,
                                                    color: const Color(0xFF1E1E1E),
                                                    child: const Center(
                                                      child: Icon(
                                                        Icons.music_note_rounded,
                                                        color: Color(0xFFF15A24),
                                                        size: 32,
                                                      ),
                                                    ),
                                                  ))
                                            : CachedNetworkImage(
                                                imageUrl: song.thumbnailUrl,
                                                width: 150,
                                                height: 110,
                                                fit: BoxFit.cover,
                                                placeholder: (context, url) => Container(
                                                  width: 150,
                                                  height: 110,
                                                  color: const Color(0xFF1E1E1E),
                                                  child: const Center(
                                                    child: SizedBox(
                                                      width: 20,
                                                      height: 20,
                                                      child: CircularProgressIndicator(
                                                        strokeWidth: 1.5,
                                                        color: Color(0xFFF15A24),
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                errorWidget: (context, url, error) => Container(
                                                  width: 150,
                                                  height: 110,
                                                  color: const Color(0xFF1E1E1E),
                                                  child: const Center(
                                                    child: AppLogo(size: 32, showText: false),
                                                  ),
                                                ),
                                              ),
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                    Text(
                                      song.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    Text(
                                      song.artist,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: Color(0xFF888888),
                                        fontSize: 11,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                      const SizedBox(height: 10),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        // Phone: remaining history as single column list
        if (remainingHistory.isNotEmpty) {
          slivers.add(
            SliverList(
              delegate: SliverChildBuilderDelegate((context, index) {
                final song = remainingHistory[index];
                final isFavorite = songProvider.favorites.any(
                  (s) => s.id == song.id,
                );

                return Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: maxW),
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: hPad),
                      child: SongTile(
                        song: song,
                        isPlaying: song.id == currentSong?.id,
                        isFavorite: isFavorite,
                        onFavoritePressed: () =>
                            songProvider.toggleFavorite(song),
                        onTap: () => songProvider.playSong(
                          song,
                          queue: songProvider.history,
                          index: songProvider.history.indexOf(song),
                        ),
                      ),
                    ),
                  ),
                );
              }, childCount: remainingHistory.length),
            ),
          );
        }
      }
    }

    // 2. SEARCH RESULTS SECTION
    if (_selectedIndex == 0 && results.isNotEmpty) {
      final filteredResults = results.toList();
      final columns = Responsive.songListColumnCount(context);

        if (columns > 1) {
          slivers.add(
            SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: hPad),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  crossAxisSpacing: 16,
                  mainAxisSpacing: 16,
                  childAspectRatio: 1.22,
                ),
                delegate: SliverChildBuilderDelegate((context, index) {
                  final song = filteredResults[index];
                  final isFavorite = songProvider.favorites.any(
                    (s) => s.id == song.id,
                  );
                  return TabletSongCard(
                    song: song,
                    isPlaying: song.id == currentSong?.id,
                    isFavorite: isFavorite,
                    onFavoritePressed: () => songProvider.toggleFavorite(song),
                    onTap: () => songProvider.playSong(
                      song,
                      queue: filteredResults,
                      index: index,
                    ),
                  );
                }, childCount: filteredResults.length),
              ),
            ),
          );
      } else {
        // Phone: single column list
        slivers.add(
          SliverList(
            delegate: SliverChildBuilderDelegate((context, index) {
              final song = filteredResults[index];
              final isFavorite = songProvider.favorites.any(
                (s) => s.id == song.id,
              );

              return Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxW),
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: hPad),
                    child: SongTile(
                      song: song,
                      isPlaying: song.id == currentSong?.id,
                      isFavorite: isFavorite,
                      onFavoritePressed: () =>
                          songProvider.toggleFavorite(song),
                      onTap: () => songProvider.playSong(
                        song,
                        queue: filteredResults,
                        index: index,
                      ),
                    ),
                  ),
                ),
              );
            }, childCount: filteredResults.length),
          ),
        );
      }
    }

    return slivers;
  }


  Widget _buildBottomNav() {
    final l10n = AppLocalizations.of(context)!;
    return Container(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: Color(0xFF1A1A1A), width: 0.5)),
      ),
      child: BottomNavigationBar(
        backgroundColor: Colors.black,
        selectedItemColor: const Color(0xFFF15A24),
        unselectedItemColor: const Color(0xFF555555),
        selectedLabelStyle: const TextStyle(
          fontWeight: FontWeight.w600,
          fontSize: 11,
        ),
        unselectedLabelStyle: const TextStyle(
          fontWeight: FontWeight.w400,
          fontSize: 11,
        ),
        currentIndex: _selectedIndex,
        onTap: _onItemTapped,
        type: BottomNavigationBarType.fixed,
        elevation: 0,
        items: [
          BottomNavigationBarItem(
            icon: const Padding(
              padding: EdgeInsets.only(bottom: 4),
              child: Icon(Icons.home_filled, size: 22),
            ),
            label: l10n.tabMusic,
          ),
          BottomNavigationBarItem(
            icon: const Padding(
              padding: EdgeInsets.only(bottom: 4),
              child: Icon(Icons.explore_outlined, size: 22),
            ),
            label: l10n.tabExplore,
          ),
          BottomNavigationBarItem(
            icon: const Padding(
              padding: EdgeInsets.only(bottom: 4),
              child: Icon(Icons.folder_rounded, size: 22),
            ),
            label: l10n.tabLocalFiles,
          ),
          BottomNavigationBarItem(
            icon: const Padding(
              padding: EdgeInsets.only(bottom: 4),
              child: Icon(Icons.library_music_outlined, size: 22),
            ),
            label: l10n.tabLibrary,
          ),
        ],
      ),
    );
  }

  Widget _buildPlaylistGrid(SongProvider provider, List<Song> results) {
    final l10n = AppLocalizations.of(context)!;
    final currentSong = provider.currentSong;
    final items = [
      Playlist(
        id: -1,
        name: l10n.favorites,
        createdAt: DateTime.now().toIso8601String(),
        songs: provider.favorites,
      ),
      ...provider.playlists,
    ];

    final isTablet = Responsive.isTablet(context);
    final crossAxisCount = Responsive.gridCrossAxisCount(
      context,
      phone: 2,
      tablet: 3,
    );

    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: crossAxisCount,
        crossAxisSpacing: isTablet ? 16 : 12,
        mainAxisSpacing: isTablet ? 16 : 12,
        childAspectRatio: 16 / 10,
      ),
      itemCount: items.length,
      itemBuilder: (context, index) {
        final playlist = items[index];
        final isFavorite = playlist.id == -1;

        return ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Background + image + gradient รวมใน Container เดียว
              // เพื่อหลีกเลี่ยง GPU alpha compositing bug บน Android head unit
              Container(
                color: const Color(0xFF1A1A1A),
                foregroundDecoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    stops: const [0.3, 1.0],
                    colors: [
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.85),
                    ],
                  ),
                ),
                child: playlist.songs.isNotEmpty
                    ? CachedNetworkImage(
                        imageUrl: playlist.songs[0].maxResThumbnailUrl,
                        fit: BoxFit.cover,
                        errorWidget: (context, url, error) =>
                            CachedNetworkImage(
                              imageUrl: playlist.songs[0].hqThumbnailUrl,
                              fit: BoxFit.cover,
                              errorWidget: (context, url, err) => const Center(
                                child: AppLogo(size: 40, showText: false),
                              ),
                            ),
                      )
                    : Center(
                        child: Icon(
                          isFavorite
                              ? Icons.favorite_rounded
                              : Icons.queue_music_rounded,
                          color: isFavorite
                              ? const Color(0xFFFF4466).withValues(alpha: 0.4)
                              : const Color(0xFF444444),
                          size: 36,
                        ),
                      ),
              ),
              // Favorite badge
              if (isFavorite)
                Positioned(
                  top: 8,
                  left: 8,
                  child: Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFF4466).withValues(alpha: 0.9),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: const Icon(
                      Icons.favorite_rounded,
                      color: Colors.white,
                      size: 11,
                    ),
                  ),
                ),
              // Song count badge
              Positioned(
                top: 8,
                right: 8,
                child: Row(
                  children: [
                    if (playlist.songs.any((s) => s.id == currentSong?.id))
                      Container(
                        margin: const EdgeInsets.only(right: 6),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF15A24).withValues(alpha: 0.9),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: const Row(
                          children: [
                            MiniEqualizer(color: Colors.white, size: 8),
                            SizedBox(width: 4),
                            Text(
                              'Playing',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 8,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        ),
                      ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.6),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        '${playlist.songs.length}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 0.2,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // Title + subtitle on gradient
              Positioned(
                left: 10,
                right: 10,
                bottom: 10,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      playlist.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.1,
                        shadows: [Shadow(color: Colors.black, blurRadius: 6)],
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${playlist.songs.length} เพลง',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.65),
                        fontSize: 10,
                        shadows: const [
                          Shadow(color: Colors.black, blurRadius: 4),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              // Ripple overlay
              Positioned.fill(
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    splashColor: Colors.white.withValues(alpha: 0.08),
                    highlightColor: Colors.white.withValues(alpha: 0.04),
                    onTap: () {
                      Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (context) =>
                              PlaylistScreen(playlist: playlist),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildLocalMusicTab(SongProvider songProvider) {
    final l10n = AppLocalizations.of(context)!;
    final selectedUsb = songProvider.selectedUsbVolume;
    final isViewingUsb = selectedUsb != null;
    final usbVolumes = songProvider.usbVolumes;
    final isBusy = songProvider.isScanning || songProvider.isScanningUsb;

    final rawSongs = isViewingUsb
        ? songProvider.selectedUsbSongs
        : songProvider.localSongs;

    final query = _localFilterQuery.trim().toLowerCase();
    final displayedSongs = query.isEmpty
        ? rawSongs
        : rawSongs
              .where(
                (s) =>
                    s.title.toLowerCase().contains(query) ||
                    s.artist.toLowerCase().contains(query),
              )
              .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ── Header + USB Refresh ──
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.localMusicTitle,
                    style: const TextStyle(
                      fontSize: 28,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    l10n.localMusicSubtitle,
                    style: const TextStyle(
                      color: Color(0xFF888888),
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            GestureDetector(
              onTap: songProvider.isRefreshingUsb
                  ? null
                  : () => songProvider.refreshUsbVolumes(autoScanNew: true),
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: const Color(0xFF161616),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: const Color(0xFF282828)),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (songProvider.isRefreshingUsb)
                      const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          color: Color(0xFFF15A24),
                          strokeWidth: 2,
                        ),
                      )
                    else
                      const Icon(
                        Icons.usb_rounded,
                        color: Color(0xFFF15A24),
                        size: 16,
                      ),
                    const SizedBox(width: 6),
                    Text(
                      l10n.usbRefresh,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 18),

        // ── Storage / USB Drive Cards ──
        Text(
          l10n.usbDrivesTitle,
          style: const TextStyle(
            color: Color(0xFFAAAAAA),
            fontSize: 12,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.4,
          ),
        ),
        const SizedBox(height: 10),
        SizedBox(
          height: 86,
          child: ListView(
            scrollDirection: Axis.horizontal,
            children: [
              // Card 1: Device / Saved Local Songs
              _buildStorageSourceCard(
                icon: Icons.smartphone_rounded,
                title: l10n.usbDeviceStorage,
                subtitle: l10n.songCount(songProvider.localSongs.length),
                isSelected: !isViewingUsb,
                badgeColor: const Color(0xFFF15A24),
                onTap: () {
                  _localFilterController.clear();
                  setState(() => _localFilterQuery = '');
                  songProvider.selectUsbVolume(null);
                },
              ),
              // Card 2..N: Connected USB Drives
              ...usbVolumes.map((vol) {
                final volSongs = songProvider.usbSongsFor(vol.id);
                final isSelected = selectedUsb?.id == vol.id;
                final sub = volSongs.isNotEmpty
                    ? '${l10n.songCount(volSongs.length)}${vol.formattedSpace.isNotEmpty ? ' • ${vol.formattedSpace}' : ''}'
                    : (vol.formattedSpace.isNotEmpty
                          ? vol.formattedSpace
                          : l10n.usbConnected);
                return Padding(
                  padding: const EdgeInsets.only(left: 10),
                  child: _buildStorageSourceCard(
                    icon: Icons.usb_rounded,
                    title: vol.name,
                    subtitle: sub,
                    isSelected: isSelected,
                    badgeColor: const Color(0xFF2ECC71),
                    showConnectedDot: true,
                    onTap: () {
                      _localFilterController.clear();
                      setState(() => _localFilterQuery = '');
                      songProvider.selectUsbVolume(vol);
                    },
                  ),
                );
              }),
            ],
          ),
        ),

        // กรณียังไม่ได้เสียบ USB → แสดงแถบสถานะเล็กๆ เพื่อแจ้งว่ารองรับ USB อัตโนมัติ
        if (usbVolumes.isEmpty) ...[
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF121212),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFF222222)),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.usb_rounded,
                  color: Color(0xFF666666),
                  size: 18,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    l10n.usbNotDetected,
                    style: const TextStyle(
                      color: Color(0xFF777777),
                      fontSize: 12,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: 16),

        // ── Contextual Actions (Device vs USB) ──
        if (!isViewingUsb) ...[
          Row(
            children: [
              Expanded(
                child: _buildLocalActionButton(
                  icon: Icons.create_new_folder_rounded,
                  label: l10n.addFolder,
                  onTap: () => songProvider.addLocalFolder(),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _buildLocalActionButton(
                  icon: Icons.audio_file_rounded,
                  label: l10n.addFiles,
                  onTap: () => songProvider.addLocalFiles(),
                ),
              ),
            ],
          ),
        ] else ...[
          // แถบข้อมูล USB Drive + ปุ่มสแกนใหม่
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: const Color(0xFF151A16),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: const Color(0xFF2ECC71).withValues(alpha: 0.3),
              ),
            ),
            child: Row(
              children: [
                const Icon(
                  Icons.usb_rounded,
                  color: Color(0xFF2ECC71),
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        selectedUsb.name,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        selectedUsb.path,
                        style: const TextStyle(
                          color: Color(0xFF888888),
                          fontSize: 11,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                GestureDetector(
                  onTap: isBusy
                      ? null
                      : () => songProvider.scanUsbVolume(
                          selectedUsb,
                          forceRescan: true,
                        ),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFF222222),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.refresh_rounded,
                          color: Color(0xFFF15A24),
                          size: 16,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          l10n.usbRescan,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),

          // แจ้งเตือนขอสิทธิ์ All Files Access บน Android 11+ หากยังอ่าน USB ไม่ได้ครบ
          if (!songProvider.hasAllFilesPermission &&
              (!selectedUsb.canRead || rawSongs.isEmpty) &&
              !isBusy) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFF24160A),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: const Color(0xFFF15A24).withValues(alpha: 0.45),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.folder_shared_rounded,
                    color: Color(0xFFF15A24),
                    size: 20,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      l10n.usbPermissionTitle,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFF15A24),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () =>
                        songProvider.requestAllFilesPermissionForUsb(),
                    child: Text(
                      l10n.usbPermissionAction,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],

          // โฟลเดอร์ย่อยภายใน USB Drive (แสดงเมื่อมีมากกว่า 1 โฟลเดอร์)
          if (songProvider.selectedUsbFolders.length > 1 && !isBusy) ...[
            const SizedBox(height: 12),
            SizedBox(
              height: 36,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  _buildUsbFolderChip(
                    label: l10n.usbAllFolders,
                    isSelected: songProvider.selectedUsbFolder.isEmpty,
                    onTap: () => songProvider.selectUsbFolder(''),
                  ),
                  ...songProvider.selectedUsbFolders.map((folder) {
                    final display = folder == '/' ? 'Root (/)' : folder;
                    return Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: _buildUsbFolderChip(
                        label: display,
                        isSelected: songProvider.selectedUsbFolder == folder,
                        onTap: () => songProvider.selectUsbFolder(folder),
                      ),
                    );
                  }),
                ],
              ),
            ),
          ],
        ],
        const SizedBox(height: 16),

        // ── สถานะกำลังสแกน ──
        if (isBusy) ...[
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 32),
              child: Column(
                children: [
                  const CircularProgressIndicator(
                    color: Color(0xFFF15A24),
                    strokeWidth: 2.5,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    l10n.scanningFiles,
                    style: const TextStyle(
                      color: Color(0xFF777777),
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],

        // ── ช่องค้นหาเร็วในรายการเพลง Local / USB ──
        if (rawSongs.isNotEmpty && !isBusy) ...[
          Container(
            height: 42,
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(
              color: const Color(0xFF141414),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFF242424)),
            ),
            child: TextField(
              controller: _localFilterController,
              onChanged: (val) => setState(() => _localFilterQuery = val),
              style: const TextStyle(color: Colors.white, fontSize: 13),
              decoration: InputDecoration(
                hintText: l10n.usbSearchHint,
                hintStyle: const TextStyle(
                  color: Color(0xFF666666),
                  fontSize: 13,
                ),
                prefixIcon: const Icon(
                  Icons.search_rounded,
                  color: Color(0xFF777777),
                  size: 18,
                ),
                suffixIcon: _localFilterQuery.isNotEmpty
                    ? IconButton(
                        icon: const Icon(
                          Icons.close_rounded,
                          color: Color(0xFF777777),
                          size: 18,
                        ),
                        onPressed: () {
                          _localFilterController.clear();
                          setState(() => _localFilterQuery = '');
                        },
                      )
                    : null,
                border: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
              ),
            ),
          ),
        ],

        // ── แสดงจำนวนเพลง + ปุ่มเล่นทั้งหมด/สุ่มเล่น ──
        if (displayedSongs.isNotEmpty && !isBusy) ...[
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: const Color(0xFF141414),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: const Color(0xFF222222)),
            ),
            child: Row(
              children: [
                Icon(
                  isViewingUsb ? Icons.usb_rounded : Icons.music_note_rounded,
                  color: isViewingUsb
                      ? const Color(0xFF2ECC71)
                      : const Color(0xFFF15A24),
                  size: 20,
                ),
                const SizedBox(width: 8),
                Text(
                  l10n.songCount(displayedSongs.length),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: () => songProvider.playAll(displayedSongs),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF15A24),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.play_arrow_rounded,
                          color: Colors.white,
                          size: 18,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          l10n.playAll,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                GestureDetector(
                  onTap: () => songProvider.shuffleAll(displayedSongs),
                  child: Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E1E1E),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: const Color(0xFF333333)),
                    ),
                    child: const Icon(
                      Icons.shuffle_rounded,
                      color: Color(0xFFBBBBBB),
                      size: 18,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],

        // ── รายการเพลง ──
        if (displayedSongs.isNotEmpty && !isBusy)
          ListView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: displayedSongs.length,
            itemBuilder: (context, index) {
              final song = displayedSongs[index];
              final currentSong = songProvider.currentSong;
              final isFavorite = songProvider.favorites.any(
                (s) => s.id == song.id,
              );
              final isCurrent = currentSong?.id == song.id;

              final tile = SongTile(
                song: song,
                isPlaying: isCurrent,
                isFavorite: isFavorite,
                onFavoritePressed: () => songProvider.toggleFavorite(song),
                onTap: () => songProvider.playSong(
                  song,
                  queue: displayedSongs,
                  index: index,
                ),
              );

              if (isViewingUsb) {
                return tile;
              }

              return Dismissible(
                key: Key(song.filePath ?? song.id),
                direction: DismissDirection.endToStart,
                background: Container(
                  alignment: Alignment.centerRight,
                  padding: const EdgeInsets.only(right: 20),
                  color: const Color(0xFFFF4466).withValues(alpha: 0.2),
                  child: const Icon(
                    Icons.delete_rounded,
                    color: Color(0xFFFF4466),
                  ),
                ),
                onDismissed: (_) => songProvider.removeLocalSong(song),
                child: tile,
              );
            },
          ),

        // ── Empty state ──
        if (displayedSongs.isEmpty && !isBusy)
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 48),
              child: Column(
                children: [
                  Container(
                    padding: const EdgeInsets.all(24),
                    decoration: BoxDecoration(
                      color: const Color(0xFF141414),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: const Color(0xFF222222),
                        width: 1,
                      ),
                    ),
                    child: Icon(
                      isViewingUsb
                          ? Icons.usb_rounded
                          : Icons.folder_open_rounded,
                      color: const Color(0xFF555555),
                      size: 46,
                    ),
                  ),
                  const SizedBox(height: 18),
                  Text(
                    isViewingUsb
                        ? l10n.usbNoSongsFound
                        : l10n.noLocalSongsMessage,
                    style: const TextStyle(
                      color: Color(0xFF777777),
                      fontSize: 15,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (!isViewingUsb) ...[
                    const SizedBox(height: 6),
                    Text(
                      l10n.tapToAddLocalSongsMessage,
                      style: const TextStyle(
                        color: Color(0xFF444444),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildStorageSourceCard({
    required IconData icon,
    required String title,
    required String subtitle,
    required bool isSelected,
    required Color badgeColor,
    bool showConnectedDot = false,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        width: 186,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        decoration: BoxDecoration(
          color: isSelected
              ? const Color(0xFF1F1610)
              : const Color(0xFF141414),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: isSelected
                ? const Color(0xFFF15A24)
                : const Color(0xFF252525),
            width: isSelected ? 1.6 : 1,
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: badgeColor.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(icon, color: badgeColor, size: 22),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      if (showConnectedDot) ...[
                        Container(
                          width: 7,
                          height: 7,
                          margin: const EdgeInsets.only(right: 5),
                          decoration: const BoxDecoration(
                            color: Color(0xFF2ECC71),
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: Color(0xFF888888),
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildUsbFolderChip({
    required String label,
    required bool isSelected,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: isSelected
              ? const Color(0xFFF15A24)
              : const Color(0xFF1A1A1A),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(
            color: isSelected
                ? const Color(0xFFF15A24)
                : const Color(0xFF2C2C2C),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.folder_rounded,
              size: 14,
              color: isSelected ? Colors.white : const Color(0xFF888888),
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                color: isSelected ? Colors.white : const Color(0xFFCCCCCC),
                fontSize: 12,
                fontWeight: isSelected ? FontWeight.w700 : FontWeight.w500,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLocalActionButton({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 14),
        decoration: BoxDecoration(
          color: const Color(0xFF141414),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: const Color(0xFF222222)),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, color: const Color(0xFFF15A24), size: 22),
            const SizedBox(width: 8),
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildExploreTab(SongProvider songProvider) {
    final l10n = AppLocalizations.of(context)!;
    final currentYear = DateTime.now().year;
    // List of categories
    final categories = [
      {
        'title': l10n.exploreHot,
        'subtitle': l10n.exploreHotSub(currentYear),
        'query': l10n.exploreHotQuery(currentYear),
        'icon': Icons.local_fire_department_rounded,
        'colors': [const Color(0xFFFF5722), const Color(0xFFFF9800)],
        'image': 'https://porawat.github.io/app-ads/images/photo-1.jpeg',
      },
      {
        'title': l10n.exploreRelax,
        'subtitle': l10n.exploreRelaxSub,
        'query': l10n.exploreRelaxQuery(currentYear),
        'icon': Icons.coffee_rounded,
        'colors': [const Color(0xFF795548), const Color(0xFFA1887F)],
        'image': 'https://porawat.github.io/app-ads/images/photo-2.jpeg',
      },
      {
        'title': l10n.exploreIndie,
        'subtitle': l10n.exploreIndieSub,
        'query': l10n.exploreIndieQuery,
        'icon': Icons.mic_external_on_rounded,
        'colors': [const Color(0xFFE91E63), const Color(0xFFF06292)],
        'image': 'https://porawat.github.io/app-ads/images/photo-3.jpeg',
      },
      {
        'title': l10n.explorePop,
        'subtitle': l10n.explorePopSub,
        'query': l10n.explorePopQuery(currentYear),
        'icon': Icons.public_rounded,
        'colors': [const Color(0xFF2196F3), const Color(0xFF64B5F6)],
        'image': 'https://porawat.github.io/app-ads/images/photo-4.jpeg',
      },
      {
        'title': l10n.exploreRock,
        'subtitle': l10n.exploreRockSub,
        'query': l10n.exploreRockQuery,
        'icon': Icons.electric_bolt_rounded,
        'colors': [const Color(0xFFF44336), const Color(0xFFEF5350)],
        'image': 'https://porawat.github.io/app-ads/images/photo-5.jpeg',
      },
      {
        'title': l10n.exploreSad,
        'subtitle': l10n.exploreSadSub,
        'query': l10n.exploreSadQuery(currentYear),
        'icon': Icons.water_drop_rounded,
        'colors': [const Color(0xFF3F51B5), const Color(0xFF7986CB)],
        'image': 'https://porawat.github.io/app-ads/images/photo-6.jpg',
      },
      {
        'title': l10n.exploreDance,
        'subtitle': l10n.exploreDanceSub,
        'query': l10n.exploreDanceQuery(currentYear),
        'icon': Icons.speaker_group_rounded,
        'colors': [const Color(0xFF9C27B0), const Color(0xFFE040FB)],
        'image': 'https://porawat.github.io/app-ads/images/photo-7.jpg',
      },
      {
        'title': l10n.exploreConcert,
        'subtitle': l10n.exploreConcertSub,
        'query': l10n.exploreConcertQuery,
        'icon': Icons.stadium_rounded,
        'colors': [const Color(0xFF009688), const Color(0xFF4DB6AC)],
        'image': 'https://porawat.github.io/app-ads/images/photo-8.jpeg',
      },
    ];

    final isTablet = Responsive.isTablet(context);
    final crossAxisCount = Responsive.gridCrossAxisCount(
      context,
      phone: 2,
      tablet: 4,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.exploreTitle,
          style: const TextStyle(
            fontSize: 28,
            fontWeight: FontWeight.w800,
            color: Colors.white,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          l10n.exploreSubtitle,
          style: const TextStyle(color: Color(0xFF888888), fontSize: 14),
        ),
        const SizedBox(height: 24),
        GridView.builder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: crossAxisCount,
            crossAxisSpacing: isTablet ? 24 : 16,
            mainAxisSpacing: isTablet ? 24 : 16,
            childAspectRatio: isTablet ? 1.3 : 1.1,
          ),
          itemCount: categories.length,
          itemBuilder: (context, index) {
            final cat = categories[index];
            final colors = cat['colors'] as List<Color>;
            return GestureDetector(
              onTap: () {
                _searchController.text = cat['query'] as String;
                _onItemTapped(0); // Switch to search tab
                songProvider.search(_searchController.text);
              },
              child: ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: Stack(
                  children: [
                    // Background Image + Gradient รวมเป็น layer เดียว
                    // ป้องกัน GPU pixel corruption บน Android head unit
                    Positioned.fill(
                      child: Container(
                        foregroundDecoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              Colors.black.withValues(alpha: 0.6),
                              Colors.black.withValues(alpha: 0.3),
                            ],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.1),
                            width: 1,
                          ),
                        ),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            colors: [
                              colors[0].withValues(alpha: 0.8),
                              colors[1].withValues(alpha: 0.4),
                            ],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                        ),
                        child: CachedNetworkImage(
                          imageUrl: cat['image'] as String,
                          fit: BoxFit.cover,
                          placeholder: (context, url) => Container(
                            color: Colors.white.withValues(alpha: 0.05),
                          ),
                          errorWidget: (context, url, error) =>
                              const SizedBox.shrink(),
                        ),
                      ),
                    ),
                    // Content
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 14,
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Icon(
                                cat['icon'] as IconData,
                                color: Colors.white,
                                size: 28,
                              ),
                              if (_searchController.text == cat['query'])
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(
                                      0xFFF15A24,
                                    ).withValues(alpha: 0.9),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: const Row(
                                    children: [
                                      MiniEqualizer(
                                        color: Colors.white,
                                        size: 10,
                                      ),
                                      SizedBox(width: 4),
                                      Text(
                                        'Playing',
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontSize: 9,
                                          fontWeight: FontWeight.w800,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                          Flexible(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  cat['title'] as String,
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  cat['subtitle'] as String,
                                  style: TextStyle(
                                    color: Colors.white.withValues(alpha: 0.7),
                                    fontSize: 11,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}
