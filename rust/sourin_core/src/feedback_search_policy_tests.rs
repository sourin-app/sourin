//! Real TVBox import, provider search, subscription refresh, and cold rebuild.
//! Only the HTTP peer and credential store are isolated; no Provider is mocked.
use crate::{commands_provider, model::PersistedProvider, provider::MediaProvider, state::AppState};
use axum::{http::{StatusCode, Uri}, routing::get};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    path::PathBuf,
    sync::{Arc, Mutex, Once, RwLock},
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::{sync::oneshot, time::{timeout, Duration}};

type FixtureResult<T> = std::result::Result<T, String>;
static KEYRING: Once = Once::new();
const WAIT: Duration = Duration::from_secs(30);

fn fixture_root(case: &str) -> FixtureResult<PathBuf> {
    if std::env::var("SOURIN_NO_REMOTE_AUTOSTART").ok().as_deref() != Some("1") {
        return Err("FIXTURE_ENV: SOURIN_NO_REMOTE_AUTOSTART=1 required".into());
    }
    KEYRING.call_once(|| {
        let builder = keyring::mock::default_credential_builder();
        assert!(matches!(builder.persistence(), keyring::credential::CredentialPersistence::EntryOnly));
        keyring::set_default_credential_builder(builder);
    });
    let parent = PathBuf::from(std::env::var_os("SOURIN_FEEDBACK_ARTIFACT_ROOT")
        .ok_or("FIXTURE_ENV: explicit external SOURIN_FEEDBACK_ARTIFACT_ROOT required")?);
    if !parent.is_absolute() || !parent.is_dir() || std::fs::symlink_metadata(&parent).map_err(|e| e.to_string())?.file_type().is_symlink() {
        return Err("FIXTURE_ENV: existing absolute regular external directory required".into());
    }
    let stamp = SystemTime::now().duration_since(UNIX_EPOCH).map_err(|e| e.to_string())?.as_nanos();
    let root = parent.join(format!("search-policy-{case}-{}-{stamp}", std::process::id()));
    std::fs::create_dir(&root).map_err(|e| e.to_string())?;
    Ok(root)
}

fn site(base: &str, key: &str, flag: Option<Value>, csp: bool) -> Value {
    let mut out = if csp {
        json!({"key":key,"name":key,"type":3,"api":"csp_AppYsV2","ext":format!("{base}/csp/{key}/")})
    } else {
        json!({"key":key,"name":key,"type":1,"api":format!("{base}/cms/{key}")})
    };
    if let Some(value) = flag { out["searchable"] = value; }
    out
}

fn imported_ids(reply: &Value) -> FixtureResult<BTreeMap<String, String>> {
    reply["imported"].as_array().ok_or("FIXTURE_IMPORT: missing imported rows")?.iter().map(|row| {
        Ok((row["name"].as_str().ok_or("FIXTURE_IMPORT: missing name")?.to_owned(),
            row["id"].as_str().ok_or("FIXTURE_IMPORT: missing id")?.to_owned()))
    }).collect()
}

fn only_task_sources(state: &AppState, ids: &BTreeMap<String, String>) -> FixtureResult<()> {
    for manifest in state.registry.manifests() {
        if !ids.values().any(|id| id == &manifest.id) {
            commands_provider::set_enabled_persisted(state,&manifest.id,false)?;
        }
    }
    Ok(())
}

async fn snapshot(state: &AppState, ids: &BTreeMap<String, String>, requests: &Mutex<Vec<String>>) -> FixtureResult<Value> {
    let unexpected: Vec<_> = state.registry.enabled_manifests().into_iter()
        .filter(|row| !ids.values().any(|id| id == &row.id)).map(|row|row.id).collect();
    if !unexpected.is_empty() { return Err(format!("FIXTURE_SCOPE: unrelated sources enabled: {unexpected:?}")); }
    let mut rows = BTreeMap::new();
    for (name, id) in ids {
        let provider = state.registry.get(id).ok_or("FIXTURE_PROVIDER: imported provider missing")?;
        let before = requests.lock().unwrap().len();
        let result = timeout(WAIT, provider.search("policy fixture", 1)).await.map_err(|_| "FIXTURE_TIMEOUT: direct search")?;
        let enabled = state.registry.enabled_manifests().iter().any(|row| row.id == *id);
        rows.insert(name, json!({
            "id":id, "capability":provider.manifest().capabilities.search, "enabled":enabled,
            "working":provider.manifest().working,
            "returnedItems":result.as_ref().ok().map(|page| page.items.len()),
            "errorKind":result.as_ref().err().map(|error| format!("{:?}",error.kind)),
            "newRequests":requests.lock().unwrap().len()-before,
            "healthTag":state.registry.get_lease(id).and_then(|lease| lease.health).map(|health|health.config_tag),
        }));
    }
    let before = requests.lock().unwrap().len();
    let aggregate = timeout(WAIT, state.registry.search_all("policy fixture", 1)).await.map_err(|_| "FIXTURE_TIMEOUT: registry search")?;
    let registry_requests = requests.lock().unwrap().len()-before;
    let before = requests.lock().unwrap().len();
    let tvbox = crate::tvbox_aggregate::TvboxAggregate::new(state.registry.clone(), state.data_dir.clone());
    let tvbox_result = timeout(WAIT, tvbox.search("policy fixture", 1)).await.map_err(|_| "FIXTURE_TIMEOUT: TVBox aggregate search")?;
    Ok(json!({"rows":rows,"aggregateIds":aggregate.results.iter().map(|row| row.0.clone()).collect::<Vec<_>>(),
        "aggregateSkipped":aggregate.skipped,"aggregateNewRequests":registry_requests,
        "tvboxAggregateItems":tvbox_result.as_ref().ok().map(|page|page.items.len()),
        "tvboxAggregateError":tvbox_result.as_ref().err().map(|e|e.to_string()),
        "tvboxAggregateWarnings":tvbox.take_warnings(),
        "tvboxAggregateNewRequests":requests.lock().unwrap().len()-before}))
}

async fn run_case(case: &str) -> FixtureResult<Value> {
    let root = fixture_root(case)?;
    let data = root.join("data");
    std::fs::create_dir(&data).map_err(|e|e.to_string())?;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.map_err(|e|e.to_string())?;
    let base = format!("http://{}",listener.local_addr().map_err(|e|e.to_string())?);
    let config = Arc::new(RwLock::new(json!({"sites":[]})));
    let requests = Arc::new(Mutex::new(Vec::<String>::new()));
    let peer_config = config.clone();
    let peer_requests = requests.clone();
    let app = axum::Router::new().fallback(get(move |uri: Uri| {
        let config = peer_config.clone();
        let requests = peer_requests.clone();
        async move {
            requests.lock().unwrap().push(uri.to_string());
            if uri.path() == "/subscription.json" { return (StatusCode::OK,config.read().unwrap().to_string()); }
            if uri.path().starts_with("/csp/") && uri.path().ends_with("/nav") {
                return (StatusCode::OK,json!({"code":1,"list":[{"type_id":1,"type_name":"Policy category"}]}).to_string());
            }
            if uri.path().starts_with("/cms/") && uri.query()==Some("ac=list")
                && config.read().unwrap()["rejectCmsProbe"]==true {
                return (StatusCode::SERVICE_UNAVAILABLE,"controlled category outage".to_owned());
            }
            (StatusCode::OK,json!({"code":1,"class":[{"type_id":"1","type_name":"Policy category"}],
                "list":[{"vod_id":"fixture","vod_name":"Policy fixture","type_id":"1","vod_play_url":"Episode$http://media.invalid/fixture.mp4"}],
                "page":1,"pagecount":1,"total":1}).to_string())
        }
    }));
    let (stop_tx,stop_rx)=oneshot::channel::<()>();
    let server=tokio::spawn(async move {axum::serve(listener,app).with_graceful_shutdown(async {let _=stop_rx.await;}).await});
    let observed: FixtureResult<Value> = async {
        for (name,value) in [
            ("github-discovery.json",json!({"automatic":false})),
            ("tvbox-update-schedule.json",json!({"enabled":false,"intervalSecs":86400})),
            ("global-proxy.json",json!({"mode":"custom","url":base,"scope":"all","bypass":[]})),
        ] { std::fs::write(data.join(name),serde_json::to_vec(&value).unwrap()).map_err(|e|e.to_string())?; }
        let state=AppState::bootstrap(data.clone()).await?;
        let subscription=format!("{base}/subscription.json");
        if case == "legacy" {
            let saved: Vec<PersistedProvider> = serde_json::from_value(json!([
                {"kind":"tvbox","id":"legacy-policy","name":"legacy","api":format!("{base}/cms/legacy"),"categories":[],"parsers":[]},
                {"kind":"tvbox","id":"unsupported-policy","name":"unsupported","api":"csp_LocalFile","categories":[],"parsers":[],"searchable":1}
            ])).map_err(|e|format!("FIXTURE_LEGACY_PARSE: {e}"))?;
            let mut rows=BTreeMap::new();
            for saved in saved {
                let (provider,_)=super::build_persisted_site_provider(&saved,state.proxy.clone())?;
                let name=provider.manifest().name.clone();
                let before=requests.lock().unwrap().len();
                let result=provider.search("policy fixture",1).await;
                rows.insert(name,json!({"capability":provider.manifest().capabilities.search,"ok":result.is_ok(),
                    "newRequests":requests.lock().unwrap().len()-before}));
            }
            return Ok(json!({"rows":rows}));
        }
        if case == "discovery" {
            std::fs::write(data.join("github-discovery.json"), serde_json::to_vec(&json!({
                "automatic":false,"candidates":[{"id":"policy-discovery","name":"discovery",
                "repository":"fixture/repository","configUrl":subscription,"api":"http://content.invalid/cms/discovery",
                "key":"discovery","kind":1,"status":"ready","searchable":0}]
            })).unwrap()).map_err(|e|e.to_string())?;
            let reply=crate::source_discovery::enable(&state,"policy-discovery").await?;
            let ids=BTreeMap::from([("discovery".to_owned(),"github-policy-discovery".to_owned())]);
            only_task_sources(&state,&ids)?;
            let first=snapshot(&state,&ids,&requests).await?;
            let cold=AppState::bootstrap(data.clone()).await?;
            only_task_sources(&cold,&ids)?;
            let restored=snapshot(&cold,&ids,&requests).await?;
            return Ok(json!({"initial":first,"cold":restored,"enableReply":reply}));
        }
        let choice_site=|flag| {
            let mut row=site(&base,"choice",Some(json!(flag)),false);
            if case=="update-keyless" { row.as_object_mut().unwrap().remove("key"); }
            row
        };
        let sites=if case=="import" {vec![
            site(&base,"cms-missing",None,false),site(&base,"cms-one",Some(json!(1)),false),
            site(&base,"cms-null",Some(Value::Null),false),site(&base,"cms-zero",Some(json!(0)),false),
            site(&base,"cms-two",Some(json!(2)),false),site(&base,"csp-zero",Some(json!(0)),true),
            site(&base,"csp-one",Some(json!(1)),true),
        ]} else {vec![choice_site(1)]};
        *config.write().unwrap()=json!({"sites":sites});
        let imported=super::import_tvbox_config(&state,&subscription).await?;
        let ids=imported_ids(&imported)?;
        let expected=if case=="import"{7}else{1};
        if ids.len()!=expected {return Err(format!("FIXTURE_IMPORT: expected {expected} actual {}: {imported}",ids.len()));}
        if case == "import" {
            for name in ["csp-zero", "csp-one"] {
                let id = &ids[name];
                let source = state.registry.get(id).ok_or("FIXTURE_IMPORT: missing App source")?;
                assert_eq!(source.csp_class(), Some("AppYsV2"));
                let row = imported["imported"].as_array().unwrap().iter().find(|row| row["name"] == name).unwrap();
                assert_eq!(row["categories"], 1);
                assert!(row["probeFailed"].is_null());
            }
        }
        only_task_sources(&state,&ids)?;
        let first=snapshot(&state,&ids,&requests).await?;
        if case=="import" {return Ok(json!({"initial":first,"import":imported}));}
        let id=ids.get("choice").unwrap();
        let parent=imported["originId"].as_str().ok_or("FIXTURE_IMPORT: parent identity missing")?;
        commands_provider::set_enabled_persisted(&state,id,false)?;
        *config.write().unwrap()=json!({"sites":[choice_site(0)]});
        let before_saved=commands_provider::get_provider_config(&state,id)?;
        let mut outage_status=None;
        if case=="update-probe-down" {
            config.write().unwrap()["rejectCmsProbe"]=json!(true);
            let response=reqwest::Client::builder().no_proxy().build().map_err(|e|e.to_string())?
                .get(format!("{base}/cms/choice?ac=list")).send().await.map_err(|e|e.to_string())?;
            outage_status=Some(response.status().as_u16());
            if outage_status!=Some(503) { return Err("FIXTURE_OUTAGE: category peer must actually return HTTP 503".into()); }
        }
        let before_update_requests=requests.lock().unwrap().len();
        let off_reply=super::update_tvbox_source(&state,parent,true,false).await?;
        let update_requests=requests.lock().unwrap()[before_update_requests..].to_vec();
        let after_saved=commands_provider::get_provider_config(&state,id)?;
        let off=snapshot(&state,&ids,&requests).await?;
        let cold=AppState::bootstrap(data.clone()).await?;
        only_task_sources(&cold,&ids)?;
        let restored=snapshot(&cold,&ids,&requests).await?;
        commands_provider::set_enabled_persisted(&cold,id,true)?;
        let reenabled=snapshot(&cold,&ids,&requests).await?;
        commands_provider::set_enabled_persisted(&cold,id,false)?;
        *config.write().unwrap()=json!({"sites":[choice_site(1)]});
        let on_reply=super::update_tvbox_source(&cold,parent,true,false).await?;
        let restored_support=snapshot(&cold,&ids,&requests).await?;
        Ok(json!({"initial":first,"offReply":off_reply,"off":off,"cold":restored,
            "reenabled":reenabled,"onReply":on_reply,"restoredSupport":restored_support,
            "outageStatus":outage_status,"updateRequests":update_requests,"beforeSaved":before_saved,"afterSaved":after_saved}))
    }.await;
    let _=stop_tx.send(());
    let joined=timeout(WAIT,server).await.map_err(|_|"FIXTURE_SERVER: graceful shutdown deadline")?
        .map_err(|e|format!("FIXTURE_SERVER: {e}"))?.map_err(|e|format!("FIXTURE_SERVER: {e}"))?;
    let _=joined;
    let receipt=json!({"case":case,"fixtureRoot":root,"observed":observed,"requests":*requests.lock().unwrap(),"serverGraceful":true});
    std::fs::write(root.join("receipt.json"),serde_json::to_vec_pretty(&receipt).unwrap()).map_err(|e|e.to_string())?;
    eprintln!("SEARCH_POLICY_RECEIPT={}",root.join("receipt.json").display());
    observed
}

#[tokio::test]
async fn feedback_search_policy_import_enforces_remote_without_disabling_provider() {
    let evidence=run_case("import").await.expect("real import fixture must reach target");
    let initial=&evidence["initial"];
    for name in ["cms-missing","cms-one","cms-null","csp-one"] {
        let row=&initial["rows"][name];
        assert_eq!(row["capability"],true,"{name}: missing/null defaults and explicit one are compatible");
        assert!(row["returnedItems"].as_u64().unwrap_or(0)>0,"{name}: actual decoder must return peer item");
        assert_eq!(row["newRequests"],1,"{name}: real provider made one HTTP search");
    }
    for name in ["cms-zero","cms-two","csp-zero"] {
        let row=&initial["rows"][name];
        assert_eq!(row["enabled"],true,"{name}: remote restriction is not user disabled");
        assert_eq!(row["working"],true,"{name}: search restriction is not retired source");
        assert_eq!(row["capability"],false,"SEARCH_POLICY_REMOTE_RESTRICTION_REQUIRED: {name}");
        assert_eq!(row["errorKind"],"Unsupported","{name}: direct source route rejects without faking zero results");
        assert_eq!(row["newRequests"],0,"{name}: blocked search must not hit HTTP");
    }
    assert_eq!(initial["aggregateIds"].as_array().unwrap().len(),4,"only four allowed actual providers participate");
    assert_eq!(initial["aggregateNewRequests"],4);
    assert!(initial["aggregateSkipped"].as_array().unwrap().is_empty());
    assert_eq!(initial["tvboxAggregateItems"],4,"TVBox aggregate must use the same search policy");
    assert_eq!(initial["tvboxAggregateNewRequests"],4);
    assert!(initial["tvboxAggregateWarnings"].as_array().unwrap().is_empty(),"policy exclusions are not provider failures");
}

fn assert_updated_policy(evidence: Value) {
    assert_eq!(evidence["offReply"]["updated"],true,"SEARCH_POLICY_ONLY_UPDATE_REQUIRED");
    let first=&evidence["initial"]["rows"]["choice"];
    for phase in ["off","cold","reenabled"] {
        let row=&evidence[phase]["rows"]["choice"];
        assert_eq!(row["capability"],false,"{phase}: saved remote restriction survives rebuild and local enable");
        assert_eq!(row["newRequests"],0);
        assert_eq!(row["enabled"],phase=="reenabled","{phase}: keep local choice independent");
        assert_eq!(evidence[phase]["aggregateNewRequests"],0);
        assert_eq!(evidence[phase]["tvboxAggregateItems"],0,"no searchable child is a valid empty result");
        assert_eq!(evidence[phase]["tvboxAggregateNewRequests"],0);
        assert!(evidence[phase]["tvboxAggregateWarnings"].as_array().unwrap().is_empty());
        assert_ne!(row["healthTag"],first["healthTag"],"request config identity must change with search policy");
    }
    assert_eq!(evidence["onReply"]["updated"],true);
    let restored=&evidence["restoredSupport"]["rows"]["choice"];
    assert_eq!(restored["capability"],true);
    assert_eq!(restored["enabled"],false,"remote support returning must not override local disabled choice");
    assert_eq!(restored["healthTag"],first["healthTag"],"equivalent returned configuration reuses identity");
    assert_eq!(evidence["restoredSupport"]["aggregateNewRequests"],0);
}

#[tokio::test]
async fn feedback_search_policy_update_and_cold_restore_preserve_user_choice() {
    assert_updated_policy(run_case("update").await.expect("real update fixture must reach target"));
}

#[tokio::test]
async fn feedback_search_policy_keyless_update_preserves_identity_and_choice() {
    assert_updated_policy(run_case("update-keyless").await.expect("real keyless update fixture must reach target"));
}

#[tokio::test]
async fn feedback_search_policy_only_update_does_not_depend_on_category_probe() {
    let evidence=run_case("update-probe-down").await.expect("controlled category outage must reach target");
    assert_eq!(evidence["outageStatus"],503);
    assert_eq!(evidence["offReply"]["updated"],true,"SEARCH_POLICY_MUST_APPLY_DURING_CATEGORY_OUTAGE");
    assert_eq!(evidence["beforeSaved"]["categories"],evidence["afterSaved"]["categories"],"keep exact durable categories for a pure policy change");
    assert_eq!(evidence["updateRequests"].as_array().unwrap().len(),1,"pure search policy update should only fetch the subscription");
    assert!(evidence["updateRequests"][0].as_str().unwrap().ends_with("/subscription.json"));
    assert_updated_policy(evidence);
}

#[tokio::test]
async fn feedback_search_policy_discovery_enable_and_cold_restore_keep_remote_limit() {
    let evidence=run_case("discovery").await.expect("real discovery enable must reach target");
    for phase in ["initial","cold"] {
        let row=&evidence[phase]["rows"]["discovery"];
        assert_eq!(row["enabled"],true);
        assert_eq!(row["working"],true);
        assert_eq!(row["capability"],false,"SEARCH_POLICY_DISCOVERY_RESTRICTION_REQUIRED: {phase}");
        assert_eq!(row["errorKind"],"Unsupported");
        assert_eq!(row["newRequests"],0);
        assert_eq!(evidence[phase]["aggregateNewRequests"],0);
        assert_eq!(evidence[phase]["tvboxAggregateNewRequests"],0);
        assert!(evidence[phase]["tvboxAggregateWarnings"].as_array().unwrap().is_empty());
    }
    assert!(evidence["initial"]["rows"]["discovery"]["healthTag"].is_string());
    assert_eq!(evidence["initial"]["rows"]["discovery"]["healthTag"],evidence["cold"]["rows"]["discovery"]["healthTag"]);
}

#[tokio::test]
async fn feedback_search_policy_legacy_default_and_implementation_limit() {
    let evidence=run_case("legacy").await.expect("legacy cold reconstruction must reach target");
    assert_eq!(evidence["rows"]["legacy"]["capability"],true);
    assert_eq!(evidence["rows"]["legacy"]["ok"],true);
    assert_eq!(evidence["rows"]["legacy"]["newRequests"],1);
    assert_eq!(evidence["rows"]["unsupported"]["capability"],false);
    assert_eq!(evidence["rows"]["unsupported"]["ok"],false);
    assert_eq!(evidence["rows"]["unsupported"]["newRequests"],0,"remote one cannot add unimplemented search");
}
