import 'package:flutter_test/flutter_test.dart';
import 'package:sourin_spike/core/title_match.dart';

void main() {
  group('extractCoreWorkTitle', () {
    test('剔除剧场版/季数/版本/画质/年份修饰词并保留核心片名', () {
      expect(extractCoreWorkTitle('颂乐人偶 剧场版'), '颂乐人偶');
      expect(extractCoreWorkTitle('凡人修仙传 2020'), '凡人修仙传');
      expect(extractCoreWorkTitle('大话西游之大圣娶亲加长纪念版'), '大话西游之大圣娶亲');
      expect(extractCoreWorkTitle('无职转生 第三季 4K 蓝光 中字'), '无职转生');
      expect(extractCoreWorkTitle('名侦探柯南 剧场版 第27部 HD 国语'), '名侦探柯南');
      expect(extractCoreWorkTitle('2012'), '2012');
    });
  });

  group('isNonFeatureClipTitle', () {
    test('识别删减片段/预告/花絮/解说/PV 等非正片噪声且不误伤未删减或目标本身含词', () {
      expect(
        isNonFeatureClipTitle('mujica剧场版删减片段（）', target: '颂乐人偶 剧场版'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('三体 终极预告', target: '三体'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('几分钟看完三体解说', target: '三体'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('颂乐人偶 PV', target: '颂乐人偶 剧场版'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('精彩cut合集', target: '三体'),
        isTrue,
      );
      expect(
        isNonFeatureClipTitle('大话西游之大圣娶亲 未删减版', target: '大话西游之大圣娶亲'),
        isFalse,
      );
      expect(
        isNonFeatureClipTitle('幕后玩家 1080P', target: '幕后玩家'),
        isFalse,
      );
      expect(
        isNonFeatureClipTitle('Madagascar 2005', target: 'Madagascar'),
        isFalse,
      );
    });
  });

  group('isRelevantWorkMatch', () {
    test('彻底拦截颂乐人偶剧场版误匹配并放行正片合理变体', () {
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', 'mujica剧场版删减片段（）'),
        isFalse,
      );
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', 'mujica剧场版'),
        isFalse,
      );
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', 'BanG Dream! Ave Mujica'),
        isFalse,
      );
      expect(
        isRelevantWorkMatch('猫 剧场版', '狗 剧场版'),
        isFalse,
      );
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', '颂乐人偶 剧场版 2025'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('颂乐人偶 剧场版', '颂乐人偶'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('凡人修仙传', '凡人修仙传 2020'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('大话西游之大圣娶亲', '大话西游之大圣娶亲加长纪念版'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('大话西游之大圣娶亲', '大话西游之大圣娶亲 未删减版'),
        isTrue,
      );
      expect(
        isRelevantWorkMatch('无职转生 第三季', '无职转生 第三季 到了异世界就拿出真本事 全14话'),
        isTrue,
      );
    });
  });
}
