//! Legacy unicast replies to an IPv4 multicast PTR question. A missing answer
//! is inconclusive and must never make a reachable receiver fail preflight.
use std::{
    io,
    net::{IpAddr, SocketAddr},
    time::Duration,
};
use tokio::{net::UdpSocket, time::timeout};

const QUERY: &[u8] = b"\0\0\0\0\0\x01\0\0\0\0\0\0\x08_airplay\x04_tcp\x05local\0\0\x0c\0\x01";

// Read bounded, possibly compressed labels. Keep the cursor after the original name.
fn name<'a>(data: &'a [u8], cursor: &mut usize) -> Option<Vec<&'a [u8]>> {
    let mut labels = Vec::new();
    let mut i = *cursor;
    let mut resume = None;
    for _ in 0..64 {
        let len = *data.get(i)? as usize;
        match len {
            0 => {
                *cursor = resume.unwrap_or(i + 1);
                return Some(labels);
            }
            1..=63 => {
                labels.push(data.get(i + 1..i + 1 + len)?);
                i += len + 1;
            }
            192..=255 => {
                let offset = ((len & 63) << 8) | *data.get(i + 1)? as usize;
                if offset < 12 || offset >= i {
                    return None;
                }
                resume.get_or_insert(i + 2);
                i = offset;
            }
            _ => return None,
        }
    }
    None
}

fn has_airplay(data: &[u8]) -> Option<bool> {
    let word = |i| Some(u16::from_be_bytes([*data.get(i)?, *data.get(i + 1)?]));
    if word(2)? & 0xfa0f != 0x8000 || word(4)? > 16 || word(6)? > 64 {
        return None;
    }
    let mut cursor = 12;
    for _ in 0..word(4)? {
        name(data, &mut cursor)?;
        cursor += 4;
    }
    for _ in 0..word(6)? {
        let labels = name(data, &mut cursor)?;
        let start = cursor + 10;
        let end = start + word(cursor + 8)? as usize;
        data.get(start..end)?;
        if word(cursor)? == 12
            && word(cursor + 2)? & 0x7fff == 1
            && data[cursor + 4..cursor + 8] != [0; 4]
            && labels.len() == 3
            && labels[0].eq_ignore_ascii_case(b"_airplay")
            && labels[1].eq_ignore_ascii_case(b"_tcp")
            && labels[2].eq_ignore_ascii_case(b"local")
        {
            cursor = start;
            let target = name(data, &mut cursor)?;
            if cursor == end
                && target.len() == 4
                && target[1..]
                    .iter()
                    .zip(&labels)
                    .all(|(a, b)| a.eq_ignore_ascii_case(b))
            {
                return Some(true);
            }
        }
        cursor = end;
    }
    Some(false)
}

pub(super) async fn responds(
    local: IpAddr,
    destination: SocketAddr,
    receiver: IpAddr,
) -> io::Result<bool> {
    let socket = UdpSocket::bind((local, 0)).await?;
    socket.set_multicast_ttl_v4(255)?;
    socket.send_to(QUERY, destination).await?;
    let receive = async {
        let mut buf = [0u8; 4096];
        for _ in 0..32 {
            let (len, from) = socket.recv_from(&mut buf).await?;
            if from.ip() == receiver
                && from.port() == destination.port()
                && has_airplay(&buf[..len]) == Some(true)
            {
                return Ok(true);
            }
        }
        Ok(false)
    };
    timeout(Duration::from_millis(550), receive)
        .await
        .unwrap_or(Ok(false))
}
