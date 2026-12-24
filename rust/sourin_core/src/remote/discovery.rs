//! 局域网多设备 UDP 发现协议（`SOURIN_DISCOVER_V1`）
//!
//! 仅用于同局域网内发现开启了遥控服务的 Sourin 设备（TV / 桌面 / 移动）。
//! 响应载荷严格只包含公开身份与监听端口，绝对不携带配对码或任何凭据。

use std::collections::BTreeMap;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, SocketAddrV4, UdpSocket as StdUdpSocket};
use std::sync::Arc;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use socket2::{Domain, Protocol, Socket, Type};
use tokio::net::UdpSocket;

use super::RemoteHub;

/// 默认 UDP 发现端口（紧邻 HTTP 默认端口 8642）
pub const DISCOVERY_PORT: u16 = 8643;

/// 探测报文常量
pub const DISCOVER_PROBE: &[u8] = b"SOURIN_DISCOVER_V1";

/// 发现响应协议版本
pub const DISCOVER_PROTO: &str = "sourin-remote-v1";

/// UDP 发现应答载荷（绝不包含 PIN）
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DiscoveryReply {
    pub proto: String,
    pub device_id: String,
    pub device_name: String,
    pub device_type: String,
    pub port: u16,
}

/// 面向 API / UI 展示的在线设备条目（只读，绝不包含 PIN）
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct LanPeer {
    pub device_id: String,
    pub device_name: String,
    pub device_type: String,
    pub ip: String,
    pub port: u16,
    pub url: String,
    pub is_self: bool,
}

fn build_reusable_udp_socket(bind_addr: SocketAddrV4) -> std::io::Result<StdUdpSocket> {
    let sock = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
    sock.set_reuse_address(true)?;
    #[cfg(unix)]
    {
        let _ = sock.set_reuse_port(true);
    }
    sock.set_nonblocking(true)?;
    sock.bind(&SocketAddr::V4(bind_addr).into())?;
    Ok(sock.into())
}

/// 计算局域网广播目标列表（包含全局广播与当前 /24 子网定向广播，提升不同路由器兼容性）
fn broadcast_targets(discovery_port: u16) -> Vec<SocketAddr> {
    let mut targets = vec![SocketAddr::new(
        IpAddr::V4(Ipv4Addr::BROADCAST),
        discovery_port,
    )];
    if let IpAddr::V4(v4) = super::lan_ip() {
        let [a, b, c, _] = v4.octets();
        if !v4.is_loopback() && !v4.is_unspecified() {
            let subnet_bcast = Ipv4Addr::new(a, b, c, 255);
            if subnet_bcast != Ipv4Addr::BROADCAST {
                targets.push(SocketAddr::new(IpAddr::V4(subnet_bcast), discovery_port));
            }
            targets.push(SocketAddr::new(IpAddr::V4(v4), discovery_port));
        }
    }
    targets.push(SocketAddr::new(
        IpAddr::V4(Ipv4Addr::LOCALHOST),
        discovery_port,
    ));
    targets
}

/// 在默认发现端口启动 UDP 应答监听（绑定失败仅记日志，不阻塞主 HTTP 遥控服务）
pub async fn serve_responder(
    hub: Arc<RemoteHub>,
    shutdown_rx: tokio::sync::watch::Receiver<bool>,
) {
    let bind = SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, DISCOVERY_PORT);
    let _ = serve_responder_on(hub, bind, shutdown_rx).await;
}

/// 在指定地址启动 UDP 发现应答服务（供单测使用隔离环回端口）
pub async fn serve_responder_on(
    hub: Arc<RemoteHub>,
    bind_addr: SocketAddrV4,
    mut shutdown_rx: tokio::sync::watch::Receiver<bool>,
) -> std::io::Result<SocketAddr> {
    let std_sock = build_reusable_udp_socket(bind_addr)?;
    let local_addr = std_sock.local_addr()?;
    let sock = UdpSocket::from_std(std_sock)?;

    let mut buf = [0u8; 256];
    loop {
        tokio::select! {
            changed = shutdown_rx.changed() => {
                if changed.is_err() || *shutdown_rx.borrow() {
                    break;
                }
            }
            recv = sock.recv_from(&mut buf) => {
                let Ok((n, peer)) = recv else {
                    break;
                };
                // 仅在遥控处于运行态且报文匹配时应答
                if !hub.is_running() {
                    continue;
                }
                let raw = std::str::from_utf8(&buf[..n]).unwrap_or("").trim();
                if raw.as_bytes() != DISCOVER_PROBE {
                    continue;
                }
                let info = hub.device_info();
                let reply = DiscoveryReply {
                    proto: DISCOVER_PROTO.to_string(),
                    device_id: info.device_id,
                    device_name: info.device_name,
                    device_type: info.device_type,
                    port: hub.port(),
                };
                if let Ok(payload) = serde_json::to_vec(&reply) {
                    let _ = sock.send_to(&payload, peer).await;
                }
            }
        }
    }
    Ok(local_addr)
}

/// 探测同局域网在线的 Sourin 设备列表（默认发现端口 8643）
///
/// 网络不可用或无响应时安全返回空列表，不向外抛错。
pub async fn discover_lan_peers(timeout_ms: u64) -> Vec<LanPeer> {
    let targets = broadcast_targets(DISCOVERY_PORT);
    discover_peers_with_targets(targets, timeout_ms, None).await
}

/// 带本机身份上下文的局域网发现：标记 `is_self`，并确保运行中的本机稳定出现在列表首位
pub async fn discover_lan_peers_for_hub(hub: &RemoteHub, timeout_ms: u64) -> Vec<LanPeer> {
    let self_id = hub.device_id();
    let targets = broadcast_targets(DISCOVERY_PORT);
    let mut peers = discover_peers_with_targets(targets, timeout_ms, Some(&self_id)).await;

    // 若路由器过滤了发往本机的广播回环，但本机遥控正在运行，补充本机只读条目以便前端标出「当前」
    if hub.is_running() && !peers.iter().any(|p| p.device_id == self_id) {
        let info = hub.device_info();
        let ip = super::lan_ip().to_string();
        let port = hub.port();
        peers.push(LanPeer {
            device_id: info.device_id,
            device_name: info.device_name,
            device_type: info.device_type,
            url: format!("http://{ip}:{port}/"),
            ip,
            port,
            is_self: true,
        });
    }

    sort_peers(&mut peers);
    peers
}

/// 向指定探测目标发送 UDP 发现请求并汇总去重应答（支持单测在隔离端口上验证）
pub async fn discover_peers_with_targets(
    targets: Vec<SocketAddr>,
    timeout_ms: u64,
    self_device_id: Option<&str>,
) -> Vec<LanPeer> {
    let Ok(sock) = UdpSocket::bind(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0)).await else {
        return Vec::new();
    };
    let _ = sock.set_broadcast(true);

    for target in &targets {
        let _ = sock.send_to(DISCOVER_PROBE, target).await;
    }

    let deadline = tokio::time::Instant::now() + Duration::from_millis(timeout_ms.clamp(50, 3000));
    let mut found: BTreeMap<String, LanPeer> = BTreeMap::new();
    let mut buf = [0u8; 1024];

    loop {
        let now = tokio::time::Instant::now();
        if now >= deadline {
            break;
        }
        let remain = deadline - now;
        match tokio::time::timeout(remain, sock.recv_from(&mut buf)).await {
            Ok(Ok((n, src))) => {
                let Ok(reply) = serde_json::from_slice::<DiscoveryReply>(&buf[..n]) else {
                    continue;
                };
                if reply.proto != DISCOVER_PROTO || reply.device_id.trim().is_empty() || reply.port == 0 {
                    continue;
                }
                let ip = normalize_peer_ip(src.ip(), self_device_id, &reply.device_id);
                let is_self = self_device_id.map(|id| id == reply.device_id).unwrap_or(false);
                let peer = LanPeer {
                    device_id: reply.device_id.clone(),
                    device_name: reply.device_name,
                    device_type: reply.device_type,
                    url: format!("http://{}:{}/", ip, reply.port),
                    ip,
                    port: reply.port,
                    is_self,
                };
                // 优先保留非环回 IP 的发现结果
                match found.get(&reply.device_id) {
                    Some(prev) if prev.ip != "127.0.0.1" && peer.ip == "127.0.0.1" => {}
                    _ => {
                        found.insert(reply.device_id, peer);
                    }
                }
            }
            _ => break,
        }
    }

    let mut list: Vec<LanPeer> = found.into_values().collect();
    sort_peers(&mut list);
    list
}

fn normalize_peer_ip(src_ip: IpAddr, self_device_id: Option<&str>, reply_id: &str) -> String {
    if src_ip.is_loopback() && self_device_id == Some(reply_id) {
        let lan = super::lan_ip();
        if !lan.is_loopback() {
            return lan.to_string();
        }
    }
    src_ip.to_string()
}

fn sort_peers(peers: &mut [LanPeer]) {
    peers.sort_by(|a, b| {
        b.is_self
            .cmp(&a.is_self)
            .then_with(|| a.device_name.cmp(&b.device_name))
            .then_with(|| a.device_id.cmp(&b.device_id))
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn udp_discovery_responds_when_running_and_never_leaks_pin() {
        let hub = Arc::new(RemoteHub::new());
        let pin = hub.pin();
        hub.set_fixed_pin(Some("246810".into()));
        hub.set_device_info(Some("客厅电视".into()), Some("tv".into()));
        hub.set_port(18642);
        hub.set_running(true);

        // 先在本地环回申请一个隔离随机端口，不碰 8643
        let probe_bind = StdUdpSocket::bind(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 0)).unwrap();
        let isolated_port = probe_bind.local_addr().unwrap().port();
        drop(probe_bind);

        let (tx, rx) = tokio::sync::watch::channel(false);
        let h = hub.clone();
        let server_task = tokio::spawn(async move {
            let _ = serve_responder_on(
                h,
                SocketAddrV4::new(Ipv4Addr::LOCALHOST, isolated_port),
                rx,
            )
            .await;
        });

        // 给监听任务一点点就绪时间
        tokio::time::sleep(Duration::from_millis(30)).await;

        let target = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), isolated_port);

        // 1) 原始报文校验：确认 JSON 文本绝不包含随机 PIN 或固定 PIN
        let raw_sock = UdpSocket::bind(SocketAddrV4::new(Ipv4Addr::LOCALHOST, 0))
            .await
            .unwrap();
        raw_sock.send_to(DISCOVER_PROBE, target).await.unwrap();
        let mut buf = [0u8; 1024];
        let (n, _) = tokio::time::timeout(Duration::from_millis(500), raw_sock.recv_from(&mut buf))
            .await
            .expect("应收到 UDP 发现响应")
            .unwrap();
        let raw_text = std::str::from_utf8(&buf[..n]).unwrap();
        assert!(!raw_text.contains(&pin), "发现回包绝不能包含随机 PIN");
        assert!(!raw_text.contains("246810"), "发现回包绝不能包含固定 PIN");
        assert!(!raw_text.contains("pin"), "发现回包绝不能包含 pin 字段");

        // 2) 通过 discover_peers_with_targets 解析结果
        let peers = discover_peers_with_targets(vec![target], 250, Some(&hub.device_id())).await;
        assert_eq!(peers.len(), 1);
        assert_eq!(peers[0].device_id, hub.device_id());
        assert_eq!(peers[0].device_name, "客厅电视");
        assert_eq!(peers[0].device_type, "tv");
        assert_eq!(peers[0].port, 18642);
        assert!(peers[0].is_self);

        // 3) 关闭遥控后（running=false），UDP 发现必须静默不响应
        hub.set_running(false);
        let peers_after_stop = discover_peers_with_targets(vec![target], 180, None).await;
        assert!(
            peers_after_stop.is_empty(),
            "关闭遥控后发现协议不得继续应答"
        );

        let _ = tx.send(true);
        let _ = server_task.await;
    }
}
