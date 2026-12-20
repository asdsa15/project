// 离线中国城市坐标表（1.4.6 足迹地图）。
//
// 为什么是 Dart 常量而不是 JSON 资产：pubspec.yaml 的 assets 是单文件声明
// （assets/china_provinces.json），新增资产需要改 pubspec（由其他改动占用），
// 因此把「全部省会 + 地级市 + 热门旅游城市/县」直接内置成常量，离线可用、零请求。
//
// 坐标口径：WGS84 近似值（GCJ-02 与 WGS84 偏差约 300-500m，对示意地图无影响），
// 数据由公开行政区划资料与常见地理坐标整理，覆盖 34 个省级单位。
// 参考成熟旅行足迹产品（高德/马蜂窝「点亮城市」、Wanderlog 城市图钉）：
// 低缩放只显示已点亮城市和热门目的地，放大后逐步露出全部地级市，避免一屏 400 个点糊成一片。

import 'footprint.dart';

class CityInfo {
  final String name;
  final double lat;
  final double lng;

  /// 热门旅游目的地：低缩放下优先露出。
  final bool hot;

  /// 省会/直辖市/特别行政区中心：低缩放下优先显示。
  final bool capital;

  const CityInfo(this.name, this.lat, this.lng, {this.hot = false, this.capital = false});
}

/// 省（简称，与 [normalizeProvinceName] 口径一致）→ 城市列表（省会/直辖市在前，热门在前）。
const Map<String, List<CityInfo>> kChinaCitiesByProvince = {
  '北京': [
    CityInfo('北京', 39.9042, 116.4074, hot: true, capital: true),
    CityInfo('延庆', 40.4650, 115.9850, hot: true),
  ],
  '天津': [
    CityInfo('天津', 39.3434, 117.3616, capital: true),
    CityInfo('蓟州', 40.0453, 117.4082, hot: true),
  ],
  '河北': [
    CityInfo('石家庄', 38.0428, 114.5149, capital: true),
    CityInfo('唐山', 39.6309, 118.1802),
    CityInfo('秦皇岛', 39.9354, 119.5996, hot: true),
    CityInfo('邯郸', 36.6256, 114.5391),
    CityInfo('邢台', 37.0706, 114.5048),
    CityInfo('保定', 38.8740, 115.4646),
    CityInfo('张家口', 40.7676, 114.8862, hot: true),
    CityInfo('承德', 40.9510, 117.9634, hot: true),
    CityInfo('沧州', 38.3045, 116.8388),
    CityInfo('廊坊', 39.5380, 116.6838),
    CityInfo('衡水', 37.7389, 115.6705),
    CityInfo('雄安新区', 39.0169, 116.0208, hot: true),
    CityInfo('正定', 38.1464, 114.5708, hot: true),
  ],
  '山西': [
    CityInfo('太原', 37.8706, 112.5489, capital: true),
    CityInfo('大同', 40.0768, 113.3001, hot: true),
    CityInfo('阳泉', 37.8569, 113.5804),
    CityInfo('长治', 36.1954, 113.1163),
    CityInfo('晋城', 35.4907, 112.8513),
    CityInfo('朔州', 39.3317, 112.4329),
    CityInfo('晋中', 37.6870, 112.7527),
    CityInfo('运城', 35.0264, 111.0069),
    CityInfo('忻州', 38.4167, 112.7342, hot: true),
    CityInfo('临汾', 36.0880, 111.5190),
    CityInfo('吕梁', 37.5183, 111.1440),
    CityInfo('平遥', 37.2026, 112.1763, hot: true),
  ],
  '内蒙古': [
    CityInfo('呼和浩特', 40.8424, 111.7490, capital: true),
    CityInfo('包头', 40.6574, 109.8404),
    CityInfo('乌海', 39.6538, 106.7942),
    CityInfo('赤峰', 42.2586, 118.8889),
    CityInfo('通辽', 43.6529, 122.2434),
    CityInfo('鄂尔多斯', 39.6086, 109.7810, hot: true),
    CityInfo('呼伦贝尔', 49.2116, 119.7658, hot: true),
    CityInfo('巴彦淖尔', 40.7432, 107.3876),
    CityInfo('乌兰察布', 40.9975, 113.1322),
    CityInfo('乌兰浩特', 46.0763, 122.0370),
    CityInfo('锡林浩特', 43.9332, 116.0860),
    CityInfo('阿拉善左旗', 38.8334, 105.6687),
    CityInfo('满洲里', 49.5978, 117.3787, hot: true),
    CityInfo('额济纳旗', 41.9545, 101.0555, hot: true),
  ],
  '辽宁': [
    CityInfo('沈阳', 41.8057, 123.4315, capital: true),
    CityInfo('大连', 38.9140, 121.6147, hot: true),
    CityInfo('鞍山', 41.1086, 122.9946),
    CityInfo('抚顺', 41.8807, 123.9573),
    CityInfo('本溪', 41.2940, 123.7665),
    CityInfo('丹东', 40.0008, 124.3547, hot: true),
    CityInfo('锦州', 41.0952, 121.1270),
    CityInfo('营口', 40.6674, 122.2354),
    CityInfo('阜新', 42.0217, 121.6703),
    CityInfo('辽阳', 41.2695, 123.1721),
    CityInfo('盘锦', 41.1198, 122.0709),
    CityInfo('铁岭', 42.2862, 123.8440),
    CityInfo('朝阳', 41.5737, 120.4512),
    CityInfo('葫芦岛', 40.7110, 120.8370),
    CityInfo('兴城', 40.6160, 120.7294, hot: true),
  ],
  '吉林': [
    CityInfo('长春', 43.8171, 125.3235, capital: true),
    CityInfo('吉林', 43.8378, 126.5494, hot: true),
    CityInfo('四平', 43.1707, 124.3504),
    CityInfo('辽源', 42.9027, 125.1437),
    CityInfo('通化', 41.7283, 125.9400),
    CityInfo('白山', 41.9407, 126.4233, hot: true),
    CityInfo('松原', 45.1411, 124.8252),
    CityInfo('白城', 45.6196, 122.8404),
    CityInfo('延吉', 42.8913, 129.5088, hot: true),
    CityInfo('二道白河', 42.4070, 128.1130, hot: true),
  ],
  '黑龙江': [
    CityInfo('哈尔滨', 45.8038, 126.5350, hot: true, capital: true),
    CityInfo('齐齐哈尔', 47.3543, 123.9182),
    CityInfo('鸡西', 45.2952, 130.9696),
    CityInfo('鹤岗', 47.3499, 130.2978),
    CityInfo('双鸭山', 46.6464, 131.1591),
    CityInfo('大庆', 46.5891, 125.1038),
    CityInfo('伊春', 47.7276, 128.8412),
    CityInfo('佳木斯', 46.7998, 130.3188),
    CityInfo('七台河', 45.7719, 131.0034),
    CityInfo('牡丹江', 44.5514, 129.6332, hot: true),
    CityInfo('黑河', 50.2458, 127.5285),
    CityInfo('绥化', 46.6534, 126.9688),
    CityInfo('加格达奇', 50.4113, 124.1188),
    CityInfo('漠河', 52.9736, 122.5386, hot: true),
    CityInfo('五大连池', 48.5102, 126.2053, hot: true),
  ],
  '上海': [
    CityInfo('上海', 31.2304, 121.4737, hot: true, capital: true),
  ],
  '江苏': [
    CityInfo('南京', 32.0603, 118.7969, hot: true, capital: true),
    CityInfo('无锡', 31.4912, 120.3119, hot: true),
    CityInfo('徐州', 34.2058, 117.2841),
    CityInfo('常州', 31.8107, 119.9740),
    CityInfo('苏州', 31.2989, 120.5853, hot: true),
    CityInfo('南通', 31.9802, 120.8943),
    CityInfo('连云港', 34.5967, 119.2216, hot: true),
    CityInfo('淮安', 33.6104, 119.0153),
    CityInfo('盐城', 33.3474, 120.1618),
    CityInfo('扬州', 32.3942, 119.4129, hot: true),
    CityInfo('镇江', 32.1878, 119.4253),
    CityInfo('泰州', 32.4558, 119.9230),
    CityInfo('宿迁', 33.9632, 118.2752),
    CityInfo('昆山', 31.3847, 120.9810),
    CityInfo('周庄', 31.1160, 120.8460, hot: true),
  ],
  '浙江': [
    CityInfo('杭州', 30.2741, 120.1551, hot: true, capital: true),
    CityInfo('宁波', 29.8683, 121.5440, hot: true),
    CityInfo('温州', 27.9938, 120.6994),
    CityInfo('嘉兴', 30.7461, 120.7555, hot: true),
    CityInfo('湖州', 30.8927, 120.0868),
    CityInfo('绍兴', 30.0001, 120.5802, hot: true),
    CityInfo('金华', 29.0791, 119.6474),
    CityInfo('衢州', 28.9359, 118.8742),
    CityInfo('舟山', 29.9853, 122.2072, hot: true),
    CityInfo('台州', 28.6564, 121.4207),
    CityInfo('丽水', 28.4676, 119.9228),
    CityInfo('乌镇', 30.7445, 120.4874, hot: true),
    CityInfo('千岛湖', 29.6053, 119.0420, hot: true),
    CityInfo('横店', 29.1480, 120.3005, hot: true),
  ],
  '安徽': [
    CityInfo('合肥', 31.8206, 117.2272, capital: true),
    CityInfo('芜湖', 31.3525, 118.4331),
    CityInfo('蚌埠', 32.9160, 117.3898),
    CityInfo('淮南', 32.6255, 116.9997),
    CityInfo('马鞍山', 31.6705, 118.5068),
    CityInfo('淮北', 33.9553, 116.7982),
    CityInfo('铜陵', 30.9454, 117.8121),
    CityInfo('安庆', 30.5435, 117.0634, hot: true),
    CityInfo('黄山', 29.7146, 118.3375, hot: true),
    CityInfo('滁州', 32.2556, 118.3335),
    CityInfo('阜阳', 32.8897, 115.8142),
    CityInfo('宿州', 33.6464, 116.9642),
    CityInfo('六安', 31.7349, 116.5228),
    CityInfo('亳州', 33.8446, 115.7788),
    CityInfo('池州', 30.6647, 117.4916, hot: true),
    CityInfo('宣城', 30.9407, 118.7588),
    CityInfo('宏村', 29.9167, 117.9833, hot: true),
  ],
  '福建': [
    CityInfo('福州', 26.0745, 119.2965, capital: true),
    CityInfo('厦门', 24.4798, 118.0894, hot: true),
    CityInfo('莆田', 25.4541, 119.0077),
    CityInfo('三明', 26.2634, 117.6392),
    CityInfo('泉州', 24.8741, 118.6758, hot: true),
    CityInfo('漳州', 24.5130, 117.6471),
    CityInfo('南平', 26.6417, 118.1787),
    CityInfo('龙岩', 25.0751, 117.0173),
    CityInfo('宁德', 26.6656, 119.5479),
    CityInfo('武夷山', 27.7566, 118.0353, hot: true),
  ],
  '江西': [
    CityInfo('南昌', 28.6820, 115.8579, capital: true),
    CityInfo('景德镇', 29.2688, 117.1784, hot: true),
    CityInfo('萍乡', 27.6229, 113.8540),
    CityInfo('九江', 29.7050, 116.0019, hot: true),
    CityInfo('新余', 27.8175, 114.9167),
    CityInfo('鹰潭', 28.2602, 117.0692),
    CityInfo('赣州', 25.8311, 114.9350),
    CityInfo('吉安', 27.1130, 114.9925, hot: true),
    CityInfo('宜春', 27.8144, 114.4162),
    CityInfo('抚州', 27.9490, 116.3583),
    CityInfo('上饶', 28.4549, 117.9434, hot: true),
    CityInfo('婺源', 29.2476, 117.8618, hot: true),
  ],
  '山东': [
    CityInfo('济南', 36.6512, 117.1201, capital: true),
    CityInfo('青岛', 36.0671, 120.3826, hot: true),
    CityInfo('淄博', 36.8135, 118.0550),
    CityInfo('枣庄', 34.8107, 117.3240),
    CityInfo('东营', 37.4346, 118.6747),
    CityInfo('烟台', 37.4638, 121.4479, hot: true),
    CityInfo('潍坊', 36.7069, 119.1618),
    CityInfo('济宁', 35.4149, 116.5872, hot: true),
    CityInfo('泰安', 36.1949, 117.0880, hot: true),
    CityInfo('威海', 37.5131, 122.1204, hot: true),
    CityInfo('日照', 35.4164, 119.5269, hot: true),
    CityInfo('临沂', 35.1047, 118.3564),
    CityInfo('德州', 37.4355, 116.3593),
    CityInfo('聊城', 36.4570, 115.9855),
    CityInfo('滨州', 37.3821, 117.9707),
    CityInfo('菏泽', 35.2333, 115.4809),
    CityInfo('曲阜', 35.5806, 116.9865, hot: true),
    CityInfo('蓬莱', 37.8116, 120.7620, hot: true),
  ],
  '河南': [
    CityInfo('郑州', 34.7466, 113.6254, capital: true),
    CityInfo('开封', 34.7972, 114.3076, hot: true),
    CityInfo('洛阳', 34.6197, 112.4540, hot: true),
    CityInfo('平顶山', 33.7662, 113.1927),
    CityInfo('安阳', 36.0977, 114.3928, hot: true),
    CityInfo('鹤壁', 35.7482, 114.2973),
    CityInfo('新乡', 35.3030, 113.9268),
    CityInfo('焦作', 35.2159, 113.2418),
    CityInfo('濮阳', 35.7615, 115.0290),
    CityInfo('许昌', 34.0355, 113.8523),
    CityInfo('漯河', 33.5815, 114.0166),
    CityInfo('三门峡', 34.7737, 111.2001),
    CityInfo('南阳', 32.9904, 112.5285),
    CityInfo('商丘', 34.4146, 115.6564),
    CityInfo('信阳', 32.1470, 114.0913),
    CityInfo('周口', 33.6258, 114.6967),
    CityInfo('驻马店', 32.9802, 114.0244),
    CityInfo('济源', 35.0904, 112.6027),
    CityInfo('登封', 34.4599, 113.0500, hot: true),
  ],
  '湖北': [
    CityInfo('武汉', 30.5928, 114.3055, capital: true),
    CityInfo('黄石', 30.1997, 115.0389),
    CityInfo('十堰', 32.6294, 110.7980, hot: true),
    CityInfo('宜昌', 30.6919, 111.2865, hot: true),
    CityInfo('襄阳', 32.0090, 112.1225),
    CityInfo('鄂州', 30.3904, 114.8949),
    CityInfo('荆门', 31.0354, 112.1990),
    CityInfo('孝感', 30.9248, 113.9168),
    CityInfo('荆州', 30.3348, 112.2414),
    CityInfo('黄冈', 30.4537, 114.8724),
    CityInfo('咸宁', 29.8413, 114.3225),
    CityInfo('随州', 31.6902, 113.3826),
    CityInfo('恩施', 30.2722, 109.4882, hot: true),
    CityInfo('神农架', 31.7446, 110.6757, hot: true),
    CityInfo('仙桃', 30.3625, 113.4545),
    CityInfo('潜江', 30.4021, 112.8993),
    CityInfo('天门', 30.6634, 113.1661),
    CityInfo('丹江口', 32.5404, 111.5138),
  ],
  '湖南': [
    CityInfo('长沙', 28.2282, 112.9388, capital: true),
    CityInfo('株洲', 27.8279, 113.1339),
    CityInfo('湘潭', 27.8299, 112.9441),
    CityInfo('衡阳', 26.8938, 112.5720, hot: true),
    CityInfo('邵阳', 27.2389, 111.4678),
    CityInfo('岳阳', 29.3571, 113.1289, hot: true),
    CityInfo('常德', 29.0316, 111.6987),
    CityInfo('张家界', 29.1170, 110.4792, hot: true),
    CityInfo('益阳', 28.5549, 112.3550),
    CityInfo('郴州', 25.7706, 113.0140, hot: true),
    CityInfo('永州', 26.4204, 111.6132),
    CityInfo('怀化', 27.5697, 110.0016),
    CityInfo('娄底', 27.6971, 111.9944),
    CityInfo('吉首', 28.3119, 109.7389),
    CityInfo('凤凰', 27.9483, 109.5996, hot: true),
  ],
  '广东': [
    CityInfo('广州', 23.1291, 113.2644, capital: true),
    CityInfo('韶关', 24.8104, 113.5971),
    CityInfo('深圳', 22.5431, 114.0579, hot: true),
    CityInfo('珠海', 22.2707, 113.5767, hot: true),
    CityInfo('汕头', 23.3535, 116.6820),
    CityInfo('佛山', 23.0215, 113.1214),
    CityInfo('江门', 22.5787, 113.0819),
    CityInfo('湛江', 21.2707, 110.3594),
    CityInfo('茂名', 21.6629, 110.9255),
    CityInfo('肇庆', 23.0472, 112.4651),
    CityInfo('惠州', 23.1115, 114.4161),
    CityInfo('梅州', 24.2886, 116.1222),
    CityInfo('汕尾', 22.7862, 115.3753),
    CityInfo('河源', 23.7437, 114.7004),
    CityInfo('阳江', 21.8580, 111.9822),
    CityInfo('清远', 23.6820, 113.0560),
    CityInfo('东莞', 23.0207, 113.7518),
    CityInfo('中山', 22.5176, 113.3926),
    CityInfo('潮州', 23.6567, 116.6226, hot: true),
    CityInfo('揭阳', 23.5494, 116.3728),
    CityInfo('云浮', 22.9151, 112.0444),
    CityInfo('开平', 22.3764, 112.6980, hot: true),
  ],
  '广西': [
    CityInfo('南宁', 22.8170, 108.3665, capital: true),
    CityInfo('柳州', 24.3264, 109.4281),
    CityInfo('桂林', 25.2736, 110.2900, hot: true),
    CityInfo('梧州', 23.4769, 111.2791),
    CityInfo('北海', 21.4813, 109.1202, hot: true),
    CityInfo('防城港', 21.6867, 108.3547),
    CityInfo('钦州', 21.9797, 108.6540),
    CityInfo('贵港', 23.1115, 109.5986),
    CityInfo('玉林', 22.6540, 110.1810),
    CityInfo('百色', 23.9022, 106.6160),
    CityInfo('贺州', 24.4038, 111.5667),
    CityInfo('河池', 24.6929, 108.0854),
    CityInfo('来宾', 23.7520, 109.2215),
    CityInfo('崇左', 22.3788, 107.3650, hot: true),
    CityInfo('阳朔', 24.7785, 110.4966, hot: true),
  ],
  '海南': [
    CityInfo('海口', 20.0440, 110.1999, capital: true),
    CityInfo('三亚', 18.2528, 109.5119, hot: true),
    CityInfo('儋州', 19.5209, 109.5808),
    CityInfo('琼海', 19.2584, 110.4746, hot: true),
    CityInfo('文昌', 19.5433, 110.7977),
    CityInfo('万宁', 18.7953, 110.3895, hot: true),
    CityInfo('五指山', 18.7753, 109.5169),
    CityInfo('陵水', 18.5059, 110.0367, hot: true),
    CityInfo('三沙', 16.8310, 112.3387),
  ],
  '重庆': [
    CityInfo('重庆', 29.5630, 106.5516, hot: true, capital: true),
    CityInfo('万州', 30.8079, 108.4086),
    CityInfo('涪陵', 29.7030, 107.3940),
    CityInfo('黔江', 29.5333, 108.7820),
    CityInfo('武隆', 29.3257, 107.7600, hot: true),
    CityInfo('奉节', 31.0190, 109.4650, hot: true),
    CityInfo('巫山', 31.0749, 109.8786, hot: true),
    CityInfo('酉阳', 28.8400, 108.7670, hot: true),
    CityInfo('大足', 29.7073, 105.7219, hot: true),
  ],
  '四川': [
    CityInfo('成都', 30.5728, 104.0668, hot: true, capital: true),
    CityInfo('自贡', 29.3392, 104.7784),
    CityInfo('攀枝花', 26.5823, 101.7186),
    CityInfo('泸州', 28.8718, 105.4423),
    CityInfo('德阳', 31.1270, 104.3979),
    CityInfo('绵阳', 31.4675, 104.6796),
    CityInfo('广元', 32.4357, 105.8434, hot: true),
    CityInfo('遂宁', 30.5328, 105.5929),
    CityInfo('内江', 29.5802, 105.0584),
    CityInfo('乐山', 29.5521, 103.7657, hot: true),
    CityInfo('南充', 30.8378, 106.1106),
    CityInfo('眉山', 30.0755, 103.8480),
    CityInfo('宜宾', 28.7518, 104.6432, hot: true),
    CityInfo('广安', 30.4564, 106.6333),
    CityInfo('达州', 31.2093, 107.4683),
    CityInfo('雅安', 29.9805, 103.0133, hot: true),
    CityInfo('巴中', 31.8674, 106.7476),
    CityInfo('资阳', 30.1289, 104.6276),
    CityInfo('马尔康', 31.8994, 102.2212),
    CityInfo('康定', 30.0498, 101.9623, hot: true),
    CityInfo('西昌', 27.8816, 102.2677, hot: true),
    CityInfo('九寨沟', 33.2600, 103.9180, hot: true),
    CityInfo('峨眉山', 29.6011, 103.4846, hot: true),
    CityInfo('都江堰', 30.9882, 103.6465, hot: true),
    CityInfo('稻城', 29.0379, 100.2976, hot: true),
    CityInfo('色达', 32.2680, 100.3330, hot: true),
  ],
  '贵州': [
    CityInfo('贵阳', 26.6470, 106.6302, capital: true),
    CityInfo('六盘水', 26.5925, 104.8332, hot: true),
    CityInfo('遵义', 27.7252, 106.9270, hot: true),
    CityInfo('安顺', 26.2531, 105.9476, hot: true),
    CityInfo('毕节', 27.2984, 105.3050, hot: true),
    CityInfo('铜仁', 27.7315, 109.1915, hot: true),
    CityInfo('兴义', 25.0880, 104.8950, hot: true),
    CityInfo('凯里', 26.5662, 107.9814, hot: true),
    CityInfo('都匀', 26.2598, 107.5183, hot: true),
    CityInfo('镇远', 27.0486, 108.4255, hot: true),
  ],
  '云南': [
    CityInfo('昆明', 25.0389, 102.7183, capital: true),
    CityInfo('曲靖', 25.4898, 103.7963),
    CityInfo('玉溪', 24.3520, 102.5465),
    CityInfo('保山', 25.1120, 99.1610),
    CityInfo('昭通', 27.3380, 103.7170),
    CityInfo('丽江', 26.8550, 100.2277, hot: true),
    CityInfo('普洱', 22.8252, 100.9660),
    CityInfo('临沧', 23.8776, 100.0888),
    CityInfo('楚雄', 25.0329, 101.5280),
    CityInfo('蒙自', 23.3630, 103.3750),
    CityInfo('文山', 23.3690, 104.2440, hot: true),
    CityInfo('景洪', 22.0080, 100.7970, hot: true),
    CityInfo('大理', 25.6065, 100.2676, hot: true),
    CityInfo('芒市', 24.4330, 98.5850),
    CityInfo('泸水', 25.8230, 98.8560),
    CityInfo('香格里拉', 27.8250, 99.7060, hot: true),
    CityInfo('腾冲', 25.0200, 98.4870, hot: true),
    CityInfo('建水', 23.6320, 102.8260, hot: true),
  ],
  '西藏': [
    CityInfo('拉萨', 29.6520, 91.1320, hot: true, capital: true),
    CityInfo('日喀则', 29.2670, 88.8800, hot: true),
    CityInfo('昌都', 31.1360, 97.1780),
    CityInfo('林芝', 29.6500, 94.3610, hot: true),
    CityInfo('山南', 29.2370, 91.7710),
    CityInfo('那曲', 31.4760, 92.0510),
    CityInfo('狮泉河', 32.5030, 80.1050, hot: true),
  ],
  '陕西': [
    CityInfo('西安', 34.3416, 108.9398, hot: true, capital: true),
    CityInfo('铜川', 34.8967, 108.9451),
    CityInfo('宝鸡', 34.3619, 107.2373, hot: true),
    CityInfo('咸阳', 34.3296, 108.7088),
    CityInfo('渭南', 34.4997, 109.5100),
    CityInfo('延安', 36.5853, 109.4898, hot: true),
    CityInfo('汉中', 33.0670, 107.0230, hot: true),
    CityInfo('榆林', 38.2852, 109.7340),
    CityInfo('安康', 32.6849, 109.0293),
    CityInfo('商洛', 33.8683, 109.9404),
    CityInfo('华阴', 34.5660, 110.0930, hot: true),
  ],
  '甘肃': [
    CityInfo('兰州', 36.0611, 103.8343, capital: true),
    CityInfo('嘉峪关', 39.7731, 98.2891, hot: true),
    CityInfo('金昌', 38.5201, 102.1880),
    CityInfo('白银', 36.5447, 104.1389),
    CityInfo('天水', 34.5809, 105.7249, hot: true),
    CityInfo('武威', 37.9283, 102.6380),
    CityInfo('张掖', 38.9259, 100.4498, hot: true),
    CityInfo('平凉', 35.5428, 106.6653, hot: true),
    CityInfo('酒泉', 39.7325, 98.4941),
    CityInfo('庆阳', 35.7089, 107.6437),
    CityInfo('定西', 35.5806, 104.6262),
    CityInfo('陇南', 33.4010, 104.9217),
    CityInfo('临夏', 35.6012, 103.2100),
    CityInfo('合作', 35.0000, 102.9110, hot: true),
    CityInfo('敦煌', 40.1421, 94.6619, hot: true),
  ],
  '青海': [
    CityInfo('西宁', 36.6171, 101.7782, capital: true),
    CityInfo('海东', 36.5029, 102.1043),
    CityInfo('西海镇', 36.9545, 100.9000, hot: true),
    CityInfo('同仁', 35.5177, 102.0150),
    CityInfo('共和', 36.2800, 100.6200, hot: true),
    CityInfo('玛沁', 34.4736, 100.2450),
    CityInfo('玉树', 33.0040, 97.0060),
    CityInfo('德令哈', 37.3695, 97.3701),
    CityInfo('格尔木', 36.4064, 94.9033),
    CityInfo('茶卡', 36.7910, 99.0800, hot: true),
  ],
  '宁夏': [
    CityInfo('银川', 38.4872, 106.2309, capital: true),
    CityInfo('石嘴山', 38.9846, 106.3763),
    CityInfo('吴忠', 37.9978, 106.1986),
    CityInfo('固原', 36.0158, 106.2427, hot: true),
    CityInfo('中卫', 37.5000, 105.1960, hot: true),
  ],
  '新疆': [
    CityInfo('乌鲁木齐', 43.8256, 87.6168, capital: true),
    CityInfo('克拉玛依', 45.5799, 84.8892),
    CityInfo('吐鲁番', 42.9513, 89.1895, hot: true),
    CityInfo('哈密', 42.8185, 93.5151),
    CityInfo('昌吉', 44.0112, 87.3082),
    CityInfo('博乐', 44.9036, 82.0740),
    CityInfo('库尔勒', 41.7259, 86.1746),
    CityInfo('阿克苏', 41.1688, 80.2606),
    CityInfo('阿图什', 39.7160, 76.1680),
    CityInfo('喀什', 39.4704, 75.9897, hot: true),
    CityInfo('和田', 37.1140, 79.9220),
    CityInfo('伊宁', 43.9169, 81.3242, hot: true),
    CityInfo('塔城', 46.7454, 82.9851),
    CityInfo('阿勒泰', 47.8449, 88.1396, hot: true),
    CityInfo('石河子', 44.3059, 86.0800),
    CityInfo('五家渠', 44.1665, 87.5420),
    CityInfo('阿拉尔', 40.5419, 81.2800),
    CityInfo('图木舒克', 39.8670, 79.0700),
    CityInfo('布尔津', 47.7000, 86.8700, hot: true),
    CityInfo('库车', 41.7170, 82.9620, hot: true),
  ],
  '香港': [
    CityInfo('香港', 22.3193, 114.1694, hot: true, capital: true),
  ],
  '澳门': [
    CityInfo('澳门', 22.1987, 113.5439, hot: true, capital: true),
  ],
  '台湾': [
    CityInfo('台北', 25.0330, 121.5654, hot: true, capital: true),
    CityInfo('高雄', 22.6273, 120.3014, hot: true),
    CityInfo('台中', 24.1477, 120.6736, hot: true),
    CityInfo('台南', 22.9999, 120.2270, hot: true),
    CityInfo('新北', 25.0120, 121.4650),
    CityInfo('桃园', 24.9936, 121.3010),
    CityInfo('花莲', 23.9911, 121.6112, hot: true),
    CityInfo('垦丁', 21.9470, 120.7480, hot: true),
    CityInfo('嘉义', 23.4801, 120.4491),
    CityInfo('新竹', 24.8138, 120.9675),
    CityInfo('宜兰', 24.7021, 121.7378),
    CityInfo('台东', 22.7550, 121.1500, hot: true),
    CityInfo('南投', 23.8380, 120.9870),
    CityInfo('基隆', 25.1310, 121.7410),
    CityInfo('屏东', 22.6760, 120.4940),
    CityInfo('澎湖', 23.5660, 119.5660, hot: true),
  ],
};

/// 带所属省份的城市条目（用于全局搜索/反查）。
class LocatedCity {
  final String province;
  final CityInfo city;
  const LocatedCity(this.province, this.city);
}

List<LocatedCity>? _allCitiesCache;

/// 全部城市（417 条），按省份表顺序展开。
List<LocatedCity> get allChinaCities {
  return _allCitiesCache ??= [
    for (final entry in kChinaCitiesByProvince.entries)
      for (final c in entry.value) LocatedCity(entry.key, c),
  ];
}

/// 某省（全称/简称都可）下的城市列表；未知省份返回空列表。
List<CityInfo> chinaCitiesForProvince(String rawProvince) {
  final key = normalizeProvinceName(rawProvince);
  return kChinaCitiesByProvince[key] ?? const <CityInfo>[];
}

/// 去掉城市名末尾的行政后缀：「成都市」→「成都」、「凤凰县」→「凤凰」。
String cityStem(String raw) {
  final s = raw.trim();
  if (s.length <= 2) return s;
  return s.replaceAll(RegExp(r'(特别行政区|自治州|自治县|地区|林区|市|区|县|镇)$'), '');
}

/// 在指定省份内按名称找城市（忽略「市/县/区」等后缀与空白）；找不到返回 null。
CityInfo? findCityInProvince(String rawProvince, String cityName) {
  final key = normalizeProvinceName(rawProvince);
  final list = kChinaCitiesByProvince[key];
  if (list == null) return null;
  final raw = cityName.trim().replaceAll(RegExp(r'\s+'), '');
  if (raw.isEmpty) return null;
  for (final c in list) {
    if (c.name == raw) return c;
  }
  final stem = cityStem(raw);
  for (final c in list) {
    if (cityStem(c.name) == stem) return c;
  }
  // 「成都市武侯区」「杭州西湖」等带上下文的名字：以城市名开头
  for (final c in list) {
    if (raw.startsWith(c.name) || raw.startsWith(cityStem(c.name))) return c;
  }
  return null;
}

/// 全局按名称找城市（可指定省份优先）；先精确再忽略后缀，最后前缀匹配。
LocatedCity? findChinaCity(String cityName, {String? preferProvince}) {
  final raw = cityName.trim().replaceAll(RegExp(r'\s+'), '');
  if (raw.isEmpty) return null;
  final prefer = preferProvince == null ? '' : normalizeProvinceName(preferProvince);
  LocatedCity? exact;
  LocatedCity? stemmed;
  LocatedCity? prefixed;
  for (final item in allChinaCities) {
    final hitExact = item.city.name == raw;
    final hitStem = cityStem(item.city.name) == cityStem(raw);
    final hitPrefix = raw.startsWith(item.city.name) || raw.startsWith(cityStem(item.city.name));
    if (hitExact) {
      if (prefer.isNotEmpty && item.province == prefer) return item;
      exact ??= item;
    } else if (hitStem) {
      if (prefer.isNotEmpty && item.province == prefer) return item;
      stemmed ??= item;
    } else if (hitPrefix && raw.length >= 2) {
      if (prefer.isNotEmpty && item.province == prefer) return item;
      prefixed ??= item;
    }
  }
  return exact ?? stemmed ?? prefixed;
}

/// 由经纬度反查最近的内置城市（用于 GPS/地图选点后尽量把城市名落到已知城市）。
/// 仅在 [maxKm] 公里内命中，否则返回 null（由逆地理编码结果兜底）。
LocatedCity? nearestChinaCity(double lat, double lng, {double maxKm = 45}) {
  LocatedCity? best;
  var bestD = double.infinity;
  for (final item in allChinaCities) {
    final dx = (item.city.lng - lng) * 111.32 * _cosDeg(lat);
    final dy = (item.city.lat - lat) * 110.57;
    final d = dx * dx + dy * dy;
    if (d < bestD) {
      bestD = d;
      best = item;
    }
  }
  if (best == null) return null;
  return bestD <= maxKm * maxKm ? best : null;
}

double _cosDeg(double deg) {
  final r = deg * 3.141592653589793 / 180.0;
  // 近似 cos，避免为一个小函数引入 dart:math 的额外 import 冲突。
  var x = r;
  // 归一化到 [-pi, pi]
  const twoPi = 6.283185307179586;
  while (x > 3.141592653589793) {
    x -= twoPi;
  }
  while (x < -3.141592653589793) {
    x += twoPi;
  }
  // 泰勒展开到 x^8/8!，纬度范围内误差 < 1e-4
  final x2 = x * x;
  return 1 - x2 / 2 + x2 * x2 / 24 - x2 * x2 * x2 / 720 + x2 * x2 * x2 * x2 / 40320;
}

/// 本地离线搜索（服务端地点搜索失败时的兜底，也用于输入时立刻出候选）：
/// 匹配城市名/省名/热门标记，热门与省会优先。
List<LocatedCity> searchLocalChinaCities(String query, {int limit = 8}) {
  final q = query.trim().replaceAll(RegExp(r'\s+'), '');
  if (q.isEmpty) return const [];
  final qStem = cityStem(q);
  final starts = <LocatedCity>[];
  final contains = <LocatedCity>[];
  final byProvince = <LocatedCity>[];
  for (final item in allChinaCities) {
    final name = item.city.name;
    final stem = cityStem(name);
    if (name == q || stem == qStem) {
      starts.insert(0, item);
    } else if (name.startsWith(q) || stem.startsWith(qStem)) {
      starts.add(item);
    } else if (name.contains(q) || stem.contains(qStem)) {
      contains.add(item);
    } else if (item.province.contains(q)) {
      byProvince.add(item);
    }
  }
  int rank(LocatedCity a, LocatedCity b) {
    // 热门/省会优先，再按名字长度（越短越可能是主城市）
    final ra = (a.city.capital ? 0 : 2) + (a.city.hot ? 0 : 1);
    final rb = (b.city.capital ? 0 : 2) + (b.city.hot ? 0 : 1);
    if (ra != rb) return ra.compareTo(rb);
    return a.city.name.length.compareTo(b.city.name.length);
  }

  starts.sort(rank);
  contains.sort(rank);
  return [...starts, ...contains, ...byProvince].take(limit).toList(growable: false);
}

/// 城市标记在底图上的最小可见缩放级别（[lit] 为已点亮城市：始终显示）。
double cityDotMinScale(CityInfo city, {required bool lit}) {
  if (lit) return 1.0;
  if (city.capital) return 1.0;
  if (city.hot) return 1.5;
  return 2.2;
}

/// 城市文字标签的最小可见缩放级别：点亮城市在放大一档后就带名字，其余按级别逐步露出。
double cityLabelMinScale(CityInfo city, {required bool lit}) {
  if (lit) return 1.55;
  if (city.capital) return 1.7;
  if (city.hot) return 2.2;
  return 2.9;
}

bool cityDotVisibleAt(CityInfo city, double scale, {required bool lit}) =>
    scale >= cityDotMinScale(city, lit: lit) - 1e-9;

bool cityLabelVisibleAt(CityInfo city, double scale, {required bool lit}) =>
    scale >= cityLabelMinScale(city, lit: lit) - 1e-9;
