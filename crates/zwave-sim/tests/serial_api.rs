//! The Serial API calls a host such as zwave-js makes at startup.

use std::time::Duration;
use zwave_serial::{Config, DataFrame, FunctionId as F, Request, SerialApi};
use zwave_sim::node::NodeSpec;
use zwave_sim::{SimConfig, Simulator};

const T: Duration = Duration::from_secs(2);

fn start() -> (SerialApi, tokio::sync::mpsc::Receiver<DataFrame>) {
    let (host, dev) = tokio::io::duplex(16 * 1024);
    let _h = Simulator::new(SimConfig::default())
        .with_node(NodeSpec::switch("switch"))
        .spawn(dev);
    SerialApi::start(host, Config::default())
}

#[tokio::test]
async fn setup_lists_its_sub_commands() {
    let (api, _rx) = start();
    let r = api
        .request(DataFrame::request(F::SERIAL_API_SETUP, vec![0x01]), T)
        .await
        .unwrap();
    assert_eq!(r.payload[0], 0x01);
    let mask = &r.payload[2..];
    let has = |sub: u8| mask[usize::from(sub - 1) / 8] & (1 << ((sub - 1) % 8)) != 0;
    assert!(has(0x01) && has(0x02) && has(0x20) && has(0x40));
    assert!(has(0x80), "the simulator supports Long Range by default");
}

#[tokio::test]
async fn soft_reset_says_the_serial_api_started() {
    let (api, mut rx) = start();
    api.execute(Request::ack_only(DataFrame::request(F::SOFT_RESET, vec![])))
        .await
        .unwrap();
    let started = tokio::time::timeout(T, rx.recv()).await.unwrap().unwrap();
    assert_eq!(started.function, u8::from(F::SERIAL_API_STARTED));
}

#[tokio::test]
async fn suc_return_routes_succeed() {
    let (api, _rx) = start();
    for f in [F::ASSIGN_SUC_RETURN_ROUTE, F(0x55)] {
        let cb = api.next_callback_id();
        let x = api
            .execute(Request::with_callback(
                DataFrame::request(f, vec![0x02, cb]),
                T,
                cb,
                T,
            ))
            .await
            .unwrap();
        assert_eq!(x.response.unwrap().payload, vec![0x01]);
        assert_eq!(x.callback.unwrap().payload, vec![cb, 0x00]);
    }
}
