use super::*;
use crate::csp::http_context::test_support::serve;
use crate::provider::{ListRequest, MediaProvider};
use axum::response::IntoResponse;
use serde_json::json;
use std::sync::{Arc, Mutex};

const KEY: &str = "0123456789abcdef";
const IV: &str = "fedcba9876543210";

fn encrypted(value: Value) -> String {
    use aes::cipher::{block_padding::Pkcs7, BlockEncryptMut, KeyIvInit};
    let plain = value.to_string();
    let mut buffer = vec![0; plain.len() + 16];
    buffer[..plain.len()].copy_from_slice(plain.as_bytes());
    let cipher = cbc::Encryptor::<aes::Aes128>::new_from_slices(KEY.as_bytes(), IV.as_bytes()).unwrap()
        .encrypt_padded_mut::<Pkcs7>(&mut buffer, plain.len()).unwrap();
    json!({"code":1,"data":b64_encode(cipher)}).to_string()
}

fn provider(base: &str) -> crate::csp::provider::CspProvider {
    crate::csp::provider::CspProvider::for_test("appget-filters",Arc::new(AppGet::new()),
        &json!({"url":base,"dataKey":KEY,"dataIv":IV}).to_string())
}

#[tokio::test]
async fn appget_filters_preserve_source_options_order_and_refresh() {
    let response=Arc::new(Mutex::new(json!({"type_list":[
        {"type_id":72,"type_name":"接口分类乙","filter_type_list":[
            {"name":"year","list":["全部","2041","1997","2041"]},
            {"name":"class","list":["全部","源返回类型","a & 空格",""]},
            {"name":"sort","list":["最新","最热"]}]},
        {"type_id":71,"type_name":"接口分类甲"}]})));
    let reply=response.clone();
    let server=serve(move |request| {
        assert_eq!(request.uri.path(),P_INIT);
        encrypted(reply.lock().unwrap().clone()).into_response()
    }).await;
    let provider=provider(&server.url);
    let categories=serde_json::to_value(provider.categories().await.unwrap()).unwrap();
    assert_eq!(categories[0]["id"],"72");
    assert_eq!(categories[0]["filters"],json!([
        {"key":"year","name":"年份","options":[{"label":"全部","value":"全部"},{"label":"2041","value":"2041"},{"label":"1997","value":"1997"}]},
        {"key":"class","name":"类型","options":[{"label":"全部","value":"全部"},{"label":"源返回类型","value":"源返回类型"},{"label":"a & 空格","value":"a & 空格"}]},
        {"key":"sort","name":"排序","options":[{"label":"最新","value":"最新"},{"label":"最热","value":"最热"}]}
    ]));
    assert!(categories[1].get("filters").is_none());
    *response.lock().unwrap()=json!({"type_list":[{"type_id":79,"type_name":"接口新分类","filter_type_list":[{"name":"area","list":["接口新地区"]}]}]});
    let refreshed=serde_json::to_value(provider.categories().await.unwrap()).unwrap();
    assert_eq!(refreshed[0]["id"],"79");
    assert_eq!(refreshed[0]["filters"][0]["options"][0]["value"],"接口新地区");
    *response.lock().unwrap()=json!({"type_list":[]});
    assert!(provider.categories().await.unwrap().is_empty());
    assert_eq!(server.hits.lock().unwrap().len(),3,"one upstream directory request per refresh");
}

#[tokio::test]
async fn appget_filters_reach_encrypted_http_list_without_parameter_injection() {
    let server=serve(|request| {
        assert_eq!(request.uri.path(),P_FILTER);
        let query:std::collections::HashMap<String,String>=reqwest::Url::parse(&format!("http://fixture.invalid{}",request.uri)).unwrap().query_pairs().into_owned().collect();
        encrypted(json!({"recommend_list":[{"vod_id":7,"vod_name":serde_json::to_string(&query).unwrap()}],"total":1})).into_response()
    }).await;
    let provider=provider(&server.url);
    let filters:std::collections::HashMap<String,String>=[("class".into(),"a & 空格".into()),("sort".into(),"最热".into()),("year".into(),"全部".into()),("area".into(),"".into())].into();
    let page=provider.list(ListRequest {category_id:"7 & page=99".into(),page:2,filters:filters.clone()}).await.unwrap();
    let got:Value=serde_json::from_str(&page.items[0].title).unwrap();
    assert_eq!(got,json!({"page":"2","type_id":"7 & page=99","class":"a & 空格","sort":"最热","year":"全部","area":""}));
    let legacy=provider.list(ListRequest {category_id:"7".into(),page:0,filters:Default::default()}).await.unwrap();
    assert_eq!(serde_json::from_str::<Value>(&legacy.items[0].title).unwrap(),json!({"page":"1","type_id":"7"}));
    let result=provider.list(ListRequest {category_id:"7".into(),page:1,filters:[("unsupported-dimension".into(),"value".into())].into()}).await;
    assert!(result.is_err(),"unknown filters must not silently become unfiltered results");
    assert_eq!(server.hits.lock().unwrap().len(),2);
}

#[tokio::test]
async fn appget_filters_malformed_definition_is_reported_then_can_recover() {
    let response=Arc::new(Mutex::new(json!({"type_list":[{"type_id":7,"type_name":"接口分类","filter_type_list":{}}]})));
    let reply=response.clone();
    let server=serve(move |_| encrypted(reply.lock().unwrap().clone()).into_response()).await;
    let provider=provider(&server.url);
    let failure=provider.categories().await.expect_err("malformed source filters cannot look like successful no-filter directory");
    assert_eq!(failure.kind,crate::model::ErrorKind::Parse);
    *response.lock().unwrap()=json!({"type_list":[{"type_id":7,"type_name":"接口分类","filter_type_list":[]}]});
    assert!(provider.categories().await.unwrap()[0].filters.is_empty());
}
