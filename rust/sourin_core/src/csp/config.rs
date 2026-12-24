//! 旧订阅的设置占位项不提供媒体，也不能被当成远程规则执行。
pub const CLASS: &str = "Config";

pub(crate) fn is_settings_placeholder(api: &str) -> bool {
    super::class_of(api) == Some(CLASS)
}
