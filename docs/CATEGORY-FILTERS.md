# 分类筛选契约

HTTP `/categories` 和 JS `plugin.categories()` 的每个分类可附带 `filters`。不提供时按原有分类行为运行，不生成任何固定维度或选项。

```json
{
  "id": "source-category-id",
  "name": "接口分类名称",
  "filters": [{
    "key": "source-defined-key",
    "name": "接口维度名称",
    "options": [
      {"label": "接口选项名称", "value": "source-defined-value"},
      {"label": "接口不限名称", "value": ""}
    ]
  }]
}
```

`key`、名称、顺序、选项和可选的字符串 `default` 全部由源声明。`default` 必须命中该组的某个值才生效；未声明时不自动挑选第一项。空字符串是一个有效的源定义值。兼容组内 `value` 数组和 `{n,v}` 选项别名，核心输出归一为 `options` 和 `{label,value}`。这只是宿主的可选契约扩展，不代表每个上游站点都支持筛选。

页面发送 `get_list` 的 `filters: {"source-defined-key":"source-defined-value"}`。FFI 只接受字符串键值对象，错误类型不会静默转成无筛选。JS `plugin.list(req)` 从 `req.filters` 读取；HTTP Provider 沿已有契约把键值作为 URL 编码的查询参数。聚合层保留子源的分类筛选描述和请求值。旧调用不传 `filters` 时仍是空对象。

切换筛选后重新请求第1页并清理旧结果。翻页、失败重试沿用该次选择，旧响应不能覆盖新筛选结果。换分类仅采用新分类的默认值，目录重新加载时只保留仍在当前源选项中的值。

内置 CSP 适配器通过 `categories` 和 `list_filtered` 可选方法接入。AppGet 从当次 `initV119.type_list[].filter_type_list` 读取维度和选项，支持其协议中的 class/area/lang/year/sort，并将选项值 URL 编码传入列表请求。不填固定年份或地区；源返回“全部”就传该真实值。不支持的非空筛选明确报错。其他 CSP 未声明筛选时沿用原 home/list 行为，缺少协议证据的适配器不填假选项。各适配器与 HTTP/JS 宿主通道分别验收。
