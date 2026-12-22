// v1.8.1 §2.2 省市联动级联下拉：基于 china_region_tree.dart 的两级选择器
// （省 → 市），复用 AppDropdownField 的搜索 + 底部选择面板交互。
//
// 与 `region_picker_sheet.dart`（含区县三级 + 定位 + 最近使用）互补：
// 这里面向「只需省市」的轻量表单（旅游足迹 / 足迹编辑），不依赖 AppState 与网络。

import 'package:flutter/material.dart';

import '../../data/china_region_tree.dart';
import 'app_picker_fields.dart';

/// 省市联动选择结果；`province` / `city` 均为短名（如 四川 / 成都）。
/// 只选了省、还没选市时 `city` 为空串。
class AppRegionSelection {
  const AppRegionSelection({required this.province, required this.city});

  final String province;
  final String city;

  bool get isComplete => province.trim().isNotEmpty && city.trim().isNotEmpty;

  @override
  String toString() => 'AppRegionSelection($province, $city)';
}

RegionNode? _findProvinceNode(String raw) {
  final short = raw.trim();
  if (short.isEmpty) return null;
  for (final p in ChinaRegionTree.instance.provinces) {
    if (p.name == short || regionShortName(p.name) == short) return p;
  }
  return null;
}

/// 某个省下的可选城市（短名）：直辖市取自身；省直辖县级市取县级节点；
/// 其余取真正的地级市 / 州 / 盟，排除「市辖区 / 县」等占位节点。
List<RegionNode> appRegionCitiesOf(RegionNode province) {
  final provShort = regionShortName(province.name);
  if (ChinaRegionTree.isMunicipality(province)) {
    return [RegionNode(province.code, provShort)];
  }
  final out = <RegionNode>[];
  for (final c in province.children) {
    if (ChinaRegionTree.isDirectAdminPseudoCity(c)) {
      for (final d in c.children) {
        out.add(RegionNode(d.code, directAdminQueryName(d.name)));
      }
    } else if (!ChinaRegionTree.isPseudoCity(c)) {
      out.add(RegionNode(c.code, cityShortName(c.name)));
    }
  }
  if (out.isEmpty) out.add(RegionNode(province.code, provShort));
  return out;
}

/// 省市两级联动下拉。`province` / `city` 传短名（如 四川 / 成都），空串表示未选。
class AppRegionCascadeField extends StatelessWidget {
  const AppRegionCascadeField({
    super.key,
    required this.province,
    required this.city,
    required this.onChanged,
    this.provinceLabel = '省份',
    this.cityLabel = '城市',
    this.enabled = true,
    this.provinceKey,
    this.cityKey,
  });

  final String province;
  final String city;
  final ValueChanged<AppRegionSelection?> onChanged;
  final String provinceLabel;
  final String cityLabel;
  final bool enabled;
  final Key? provinceKey;
  final Key? cityKey;

  @override
  Widget build(BuildContext context) {
    final tree = ChinaRegionTree.instance;
    final provinceNode = _findProvinceNode(province);
    final provinces = <AppDropdownOption<String>>[
      for (final p in tree.provinces)
        AppDropdownOption<String>(
          value: regionShortName(p.name),
          label: regionShortName(p.name),
        ),
    ];
    final cities = provinceNode == null
        ? const <RegionNode>[]
        : appRegionCitiesOf(provinceNode);
    final cityOptions = <AppDropdownOption<String>>[
      for (final c in cities) AppDropdownOption<String>(value: c.name, label: c.name),
    ];
    final currentCity = cities.any((c) => c.name == city) ? city : null;
    final provShort = provinceNode == null ? '' : regionShortName(provinceNode.name);

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: AppDropdownField<String>(
            key: provinceKey,
            label: provinceLabel,
            value: provShort.isEmpty ? null : provShort,
            hint: '请选择省份',
            items: provinces,
            enabled: enabled,
            searchable: true,
            prefixIcon: Icons.map_outlined,
            onChanged: (v) {
              final picked = (v ?? '').trim();
              if (picked.isEmpty) {
                onChanged(const AppRegionSelection(province: '', city: ''));
                return;
              }
              final node = _findProvinceNode(picked);
              final list = node == null ? const <RegionNode>[] : appRegionCitiesOf(node);
              final autoCity = list.length == 1 ? list.first.name : '';
              onChanged(AppRegionSelection(province: picked, city: autoCity));
            },
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: AppDropdownField<String>(
            key: cityKey,
            label: cityLabel,
            value: currentCity,
            hint: provinceNode == null ? '先选省份' : '请选择城市',
            items: cityOptions,
            enabled: enabled && provinceNode != null,
            searchable: true,
            prefixIcon: Icons.location_city_outlined,
            onChanged: (v) {
              onChanged(
                AppRegionSelection(province: provShort, city: (v ?? '').trim()),
              );
            },
          ),
        ),
      ],
    );
  }
}
