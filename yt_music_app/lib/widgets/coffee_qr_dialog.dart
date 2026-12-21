import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../config/api_config.dart';

class CoffeeQrData {
  final bool enabled;
  final String maskedPhone;
  final Uint8List? qrBytes;

  const CoffeeQrData({
    required this.enabled,
    required this.maskedPhone,
    this.qrBytes,
  });
}

class CoffeeQrService {
  static const _cacheKeyQr = 'coffee_qr_b64';
  static const _cacheKeyPhone = 'coffee_qr_phone';

  static CoffeeQrData? _memoryCache;

  static Uint8List? _decodeDataUrl(String dataUrl) {
    final idx = dataUrl.indexOf(',');
    if (idx == -1) return null;
    try {
      return base64Decode(dataUrl.substring(idx + 1));
    } catch (_) {
      return null;
    }
  }

  static Future<CoffeeQrData?> loadCached() async {
    if (_memoryCache != null) return _memoryCache;
    try {
      final prefs = await SharedPreferences.getInstance();
      final b64 = prefs.getString(_cacheKeyQr);
      final phone = prefs.getString(_cacheKeyPhone) ?? '';
      if (b64 != null && b64.isNotEmpty) {
        final data = CoffeeQrData(
          enabled: true,
          maskedPhone: phone,
          qrBytes: base64Decode(b64),
        );
        _memoryCache = data;
        return data;
      }
    } catch (_) {}
    return null;
  }

  static Future<CoffeeQrData?> fetchFresh() async {
    try {
      final res = await http
          .get(Uri.parse(ApiConfig.coffeeQrUrl))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode != 200) return null;

      final jsonMap = json.decode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      if (jsonMap['ok'] != true) return null;

      final enabled = jsonMap['enabled'] == true;
      final phone = (jsonMap['maskedPhone'] as String?) ?? '';
      final qrDataUrl = (jsonMap['qrDataUrl'] as String?) ?? '';
      final bytes = enabled ? _decodeDataUrl(qrDataUrl) : null;

      final data = CoffeeQrData(
        enabled: enabled && bytes != null,
        maskedPhone: phone,
        qrBytes: bytes,
      );
      _memoryCache = data;

      final prefs = await SharedPreferences.getInstance();
      if (data.enabled && bytes != null) {
        await prefs.setString(_cacheKeyQr, base64Encode(bytes));
        await prefs.setString(_cacheKeyPhone, phone);
      } else {
        await prefs.remove(_cacheKeyQr);
        await prefs.remove(_cacheKeyPhone);
      }
      return data;
    } catch (_) {
      return null;
    }
  }

  static Future<void> prefetch() async {
    await loadCached();
    await fetchFresh();
  }
}

class CoffeeQrDialog extends StatefulWidget {
  const CoffeeQrDialog({super.key});

  static Future<void> show(BuildContext context) {
    return showDialog<void>(
      context: context,
      builder: (_) => const CoffeeQrDialog(),
    );
  }

  @override
  State<CoffeeQrDialog> createState() => _CoffeeQrDialogState();
}

class _CoffeeQrDialogState extends State<CoffeeQrDialog> {
  CoffeeQrData? _data;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cached = await CoffeeQrService.loadCached();
    if (mounted && cached != null) {
      setState(() {
        _data = cached;
        _loading = false;
      });
    }
    final fresh = await CoffeeQrService.fetchFresh();
    if (mounted) {
      setState(() {
        if (fresh != null) _data = fresh;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: const Color(0xFF161822),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(22),
        side: BorderSide(color: Colors.white.withValues(alpha: 0.12)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 300),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const Icon(
                    Icons.local_cafe_rounded,
                    color: Color(0xFFFF8A1E),
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'สนับสนุนค่ากาแฟ',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(
                      Icons.close_rounded,
                      color: Color(0xFF888888),
                      size: 20,
                    ),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (_loading && _data == null)
                const SizedBox(
                  height: 210,
                  child: Center(
                    child: CircularProgressIndicator(
                      color: Color(0xFFFF6A00),
                      strokeWidth: 2.5,
                    ),
                  ),
                )
              else if (_data == null || !_data!.enabled || _data!.qrBytes == null)
                const SizedBox(
                  height: 140,
                  child: Center(
                    child: Text(
                      'ยังไม่พร้อมแสดง QR Code',
                      style: TextStyle(color: Color(0xFFAAAAAA), fontSize: 13),
                    ),
                  ),
                )
              else
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 190,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: const Color(0xFF003D6A),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'THAI QR',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            Text(
                              'PromptPay',
                              style: TextStyle(
                                color: Color(0xFFFF9E44),
                                fontSize: 10,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 6),
                      Image.memory(
                        _data!.qrBytes!,
                        width: 190,
                        height: 190,
                        fit: BoxFit.contain,
                      ),
                      if (_data!.maskedPhone.isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          _data!.maskedPhone,
                          style: const TextStyle(
                            color: Color(0xFF333333),
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
