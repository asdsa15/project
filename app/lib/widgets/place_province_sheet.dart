// 省份城市选择弹层：点地图上一个省份后出现，列出该省内置的全部城市（离线）。
// 已点亮的城市排在最前并带金色标记；点城市 → 城市足迹/照片弹层；底部可直接添加足迹。

import 'package:flutter/material.dart';

import '../utils/china_cities.dart';

const _kTeal = Color(0xFF0F766E);

class ProvincePick {
  final String provinceShort;
  final CityInfo? city;
  final bool directAdd;

  const ProvincePick({required this.provinceShort, this.city, this.directAdd = false});
}

Future<ProvincePick?> showProvinceCitiesSheet(
  BuildContext context, {
  required String provinceShort,
  required String provinceName,
  Set<String> litCityStems = const {},
}) {
  return showModalBottomSheet<ProvincePick>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    barrierColor: const Color(0x550F172A),
    builder: (sheetContext) {
      final maxH = MediaQuery.of(sheetContext).size.height * 0.74;
      final all = chinaCitiesForProvince(provinceShort);
      // 已点亮优先，其次省会、热门，再按原表顺序（大致是主城区在前）
      final indexed = [for (var i = 0; i < all.length; i++) MapEntry(i, all[i])];
      indexed.sort((a, b) {
        int rank(CityInfo c) {
          final lit = litCityStems.contains(cityStem(c.name)) ? 0 : 100;
          final cap = c.capital ? 0 : 10;
          final hot = c.hot ? 0 : 5;
          return lit + cap + hot;
        }

        final r = rank(a.value).compareTo(rank(b.value));
        return r != 0 ? r : a.key.compareTo(b.key);
      });
      final sorted = [for (final e in indexed) e.value];
      final litCount = sorted.where((c) => litCityStems.contains(cityStem(c.name))).length;
      return ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxH),
        child: Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 8, bottom: 2),
                child: Container(
                  width: 38,
                  height: 4,
                  decoration: BoxDecoration(color: const Color(0xFFCBD5E1), borderRadius: BorderRadius.circular(2)),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
                child: Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        gradient: const LinearGradient(colors: [Color(0xFF0F766E), Color(0xFF14B8A6)]),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: const Icon(Icons.location_city_rounded, color: Colors.white, size: 20),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            provinceName.isEmpty ? '$provinceShort · 选择城市' : '$provinceName · 选择城市',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Color(0xFF0F172A)),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            all.isEmpty
                                ? '该省暂无内置城市，可直接添加足迹填城市名'
                                : '内置 ${all.length} 座城市 · 已点亮 $litCount 座 · 点城市看足迹/照片或添加',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: () => Navigator.of(sheetContext).pop(),
                      icon: const Icon(Icons.close_rounded, color: Color(0xFF475569)),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final city in sorted) _CityChip(
                        city: city,
                        lit: litCityStems.contains(cityStem(city.name)),
                        onTap: () => Navigator.of(sheetContext).pop(
                          ProvincePick(provinceShort: provinceShort, city: city),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: EdgeInsets.fromLTRB(16, 6, 16, 14 + MediaQuery.of(sheetContext).padding.bottom * 0.2),
                child: SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () => Navigator.of(sheetContext).pop(
                      ProvincePick(provinceShort: provinceShort, directAdd: true),
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: _kTeal,
                      side: const BorderSide(color: Color(0xFF99F6E4)),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    icon: const Icon(Icons.edit_location_alt_outlined, size: 18),
                    label: const Text('直接添加足迹（自己填写城市名）', style: TextStyle(fontWeight: FontWeight.w700)),
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _CityChip extends StatelessWidget {
  final CityInfo city;
  final bool lit;
  final VoidCallback onTap;

  const _CityChip({required this.city, required this.lit, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final Color bg;
    final Color fg;
    if (lit) {
      bg = const Color(0xFFFFF7E6);
      fg = const Color(0xFF92400E);
    } else if (city.hot) {
      bg = const Color(0xFFE0F7F4);
      fg = const Color(0xFF0F766E);
    } else {
      bg = const Color(0xFFF1F5F9);
      fg = const Color(0xFF334155);
    }
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(11),
      child: InkWell(
        borderRadius: BorderRadius.circular(11),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(11),
            border: Border.all(
              color: lit
                  ? const Color(0xFFFBBF24)
                  : (city.hot ? const Color(0xFF5EEAD4) : const Color(0xFFE2E8F0)),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                lit ? Icons.auto_awesome_rounded : (city.capital ? Icons.star_rounded : Icons.place_outlined),
                size: 14,
                color: lit ? const Color(0xFFF59E0B) : (city.capital ? const Color(0xFFF59E0B) : fg),
              ),
              const SizedBox(width: 4),
              Text(
                city.name,
                style: TextStyle(fontSize: 13, fontWeight: lit ? FontWeight.w800 : FontWeight.w600, color: fg),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
