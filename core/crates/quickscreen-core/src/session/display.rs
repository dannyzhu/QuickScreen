use super::{ControlMessage, OutboundTcpFrame, ReceiverServer, SenderClient, SessionError};
use serde::{Deserialize, Serialize};

/// Pixel and logical extents of the target display, never the window bounds.
/// IDs are opaque receiver-local keys, not hardware serials or display names.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DisplayTarget {
    pub id: String,
    pub width: u32,
    pub height: u32,
    pub logical_width: u32,
    pub logical_height: u32,
    pub hz: u32,
}

impl DisplayTarget {
    fn valid(&self) -> bool {
        (1..=96).contains(&self.id.len())
            && self
                .id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.:".contains(&b))
            && [
                self.width,
                self.height,
                self.logical_width,
                self.logical_height,
            ]
            .iter()
            .all(|v| (1..=32768).contains(v))
            && (1..=1000).contains(&self.hz)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DisplayState {
    /// None means the target was disconnected.
    pub current: Option<DisplayTarget>,
    /// Empty unless receiver-local policy explicitly enables remote selection.
    #[serde(default)]
    pub choices: Vec<DisplayTarget>,
}

impl DisplayState {
    pub(super) fn permits(&self, id: &str) -> bool {
        self.choices.iter().any(|target| target.id == id)
    }

    pub(super) fn valid(&self) -> bool {
        self.current.as_ref().is_none_or(DisplayTarget::valid)
            && self.choices.len() <= 32
            && self.choices.iter().enumerate().all(|(index, target)| {
                target.valid()
                    && !self.choices[..index]
                        .iter()
                        .any(|item| item.id == target.id)
            })
    }
}

impl ReceiverServer {
    pub async fn set_display_state(&self, display: DisplayState) -> bool {
        if !display.valid() {
            return false;
        }
        let mut state = self.state.lock().await;
        if state.display.as_ref() != Some(&display) {
            if let Some(active) = &state.active {
                active.display_tx.send_replace(Some(display.clone()));
            }
            state.display = Some(display);
        }
        true
    }
}

impl SenderClient {
    /// Request only. The receiver must validate again before applying a change.
    pub async fn select_display(&self, id: &str) -> Result<(), SessionError> {
        if !self
            .display
            .borrow()
            .as_ref()
            .is_some_and(|state| state.permits(id))
        {
            return Err(SessionError::UnexpectedMessage(
                "Unavailable display".into(),
            ));
        }
        let request = ControlMessage::SelectDisplay { id: id.to_owned() };
        self.tcp_tx
            .send(OutboundTcpFrame::control(request))
            .await
            .map_err(|_| SessionError::Closed)
    }

    /// None denotes an older receiver without negotiated display support.
    pub fn display_state(&self) -> Option<DisplayState> {
        self.display.borrow().clone()
    }
}
