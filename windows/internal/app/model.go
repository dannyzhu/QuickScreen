package app

import (
	"encoding/json"
	"slices"
	"strings"
)

// DeviceResolutionSpec mirrors quickscreen_win_kit::DeviceResolutionSpec.
type DeviceResolutionSpec struct {
	Width          uint32 `json:"width"`
	Height         uint32 `json:"height"`
	RefreshRateHz  uint32 `json:"refreshRateHz"`
	TierBadge      string `json:"tierBadge"`
	DimensionsText string `json:"dimensionsText"`
	CompactLabel   string `json:"compactLabel"`
	Supports4K     bool   `json:"supports4k"`
}

// DiscoveredDevice mirrors quickscreen_win_kit::DiscoveredDevice serialized DTO.
type DiscoveredDevice struct {
	WebPort            uint16               `json:"webPort"`
	ID                 string               `json:"id"`
	RoomName           string               `json:"roomName"`
	OrganizationName   string               `json:"organizationName"`
	Host               string               `json:"host"`
	Port               uint16               `json:"port"`
	SupportedCodecs    []string             `json:"supportedCodecs"`
	MaxResolution      string               `json:"maxResolution"`
	CodecCaps          string               `json:"codecCaps"`
	RequiresPin        bool                 `json:"requiresPin"`
	IsBusy             bool                 `json:"isBusy"`
	PreemptionPolicy   string               `json:"preemptionPolicy"`
	AppVersion         string               `json:"appVersion"`
	EstimatedLatencyMs *uint32              `json:"estimatedLatencyMs"`
	QuickConnectCode   *string              `json:"quickConnectCode"`
	ResolutionSpec     DeviceResolutionSpec `json:"resolutionSpec"`
}

// DisplayName returns the user-facing title of a TV device.
func (d DiscoveredDevice) DisplayName() string {
	if s := strings.TrimSpace(d.RoomName); s != "" {
		return s
	}
	return d.Host
}

// Subtitle returns organization / host metadata for the sidebar card.
func (d DiscoveredDevice) Subtitle() string {
	org := strings.TrimSpace(d.OrganizationName)
	if org != "" {
		return org
	}
	return d.Host
}

// FavoriteDeviceRecord mirrors quickscreen_win_kit::FavoriteDeviceRecord.
type FavoriteDeviceRecord struct {
	ID               string               `json:"id"`
	RoomName         string               `json:"roomName"`
	OrganizationName string               `json:"organizationName"`
	Host             string               `json:"host"`
	Port             uint16               `json:"port"`
	MaxResolution    string               `json:"maxResolution"`
	CodecCaps        string               `json:"codecCaps"`
	LastSeenAtMs     uint64               `json:"lastSeenAtMs"`
	ResolutionSpec   DeviceResolutionSpec `json:"resolutionSpec"`
}

func (f FavoriteDeviceRecord) DisplayName() string {
	if s := strings.TrimSpace(f.RoomName); s != "" {
		return s
	}
	return f.Host
}

// PhysicalDisplayInfo mirrors quickscreen_win_kit::PhysicalDisplayInfo.
type PhysicalDisplayInfo struct {
	ID          uint32 `json:"id"`
	Name        string `json:"name"`
	Width       uint32 `json:"width"`
	Height      uint32 `json:"height"`
	PixelWidth  uint32 `json:"pixelWidth"`
	PixelHeight uint32 `json:"pixelHeight"`
	IsMain      bool   `json:"isMain"`
}

// ShareableWindowInfo mirrors quickscreen_win_kit::ShareableWindowInfo.
type ShareableWindowInfo struct {
	ID               uint64  `json:"id"`
	Title            string  `json:"title"`
	AppName          string  `json:"appName"`
	ExeName          string  `json:"exeName"`
	OwningPID        uint32  `json:"owningPid"`
	Width            uint32  `json:"width"`
	Height           uint32  `json:"height"`
	IsOnScreen       bool    `json:"isOnScreen"`
	ThumbnailDataURL *string `json:"thumbnailDataUrl"`
	AppIconDataURL   *string `json:"appIconDataUrl"`
}

func (w ShareableWindowInfo) DisplayTitle() string {
	if s := strings.TrimSpace(w.Title); s != "" {
		return s
	}
	return w.AppName
}

// TelemetrySnapshot mirrors quickscreen_win_kit::TelemetrySnapshot.
type TelemetrySnapshot struct {
	RttMs               *float64 `json:"rttMs"`
	FPS                 float64  `json:"fps"`
	BitrateKbps         uint32   `json:"bitrateKbps"`
	Transport           string   `json:"transport"`
	DroppedVideoFrames  uint64   `json:"droppedVideoFrames"`
	DroppedAudioPackets uint64   `json:"droppedAudioPackets"`
	FormattedRttText    string   `json:"formattedRttText"`
	CompactRttText      string   `json:"compactRttText"`
}

// PendingCertVerification mirrors quickscreen_win_kit::PendingCertVerification.
type PendingCertVerification struct {
	ID                  string           `json:"id"`
	Device              DiscoveredDevice `json:"device"`
	ExpectedFingerprint string           `json:"expectedFingerprint"`
	ActualFingerprint   string           `json:"actualFingerprint"`
	ExpectedFormatted   string           `json:"expectedFormatted"`
	ActualFormatted     string           `json:"actualFormatted"`
}

// ActiveCastSession mirrors quickscreen_win_kit::ActiveCastSession.
type ActiveCastSession struct {
	Device             DiscoveredDevice `json:"device"`
	SessionID          string           `json:"sessionId"`
	SessionToken       string           `json:"sessionToken"`
	Codec              string           `json:"codec"`
	GracePeriodSeconds uint32           `json:"gracePeriodSeconds"`
	Mode               string           `json:"mode"`
	Width              uint32           `json:"width"`
	Height             uint32           `json:"height"`
	FPS                uint32           `json:"fps"`
	DisplayID          *uint32          `json:"displayId"`
	WindowID           *uint64          `json:"windowId"`
	WindowTitle        *string          `json:"windowTitle"`
	WindowAppName      *string          `json:"windowAppName"`
}

// SessionState decodes quickscreen_win_kit::CastSessionState tagged by "kind".
type SessionState struct {
	Kind             string             `json:"kind"`
	Device           *DiscoveredDevice  `json:"device,omitempty"`
	Nonce            string             `json:"nonce,omitempty"`
	Session          *ActiveCastSession `json:"session,omitempty"`
	RemainingSeconds uint32             `json:"remainingSeconds,omitempty"`
	By               string             `json:"by,omitempty"`
}

// AudioShareStatus decodes quickscreen_win_kit::AudioShareStatus tagged by "kind".
type AudioShareStatus struct {
	Kind       string `json:"kind"`
	LocalMuted bool   `json:"localMuted,omitempty"`
	AppName    string `json:"appName,omitempty"`
	Reason     string `json:"reason,omitempty"`
}

// VddStatus decodes quickscreen_win_kit::VddDriverStatus tagged by "kind".
type VddStatus struct {
	Kind    string `json:"kind"`
	Version string `json:"version,omitempty"`
	Message string `json:"message,omitempty"`
}

func (status VddStatus) canExtend() bool {
	return status.Kind == "installed" || status.Kind == "vmware_tools"
}

// Snapshot mirrors quickscreen_win_kit::UiAppStateSnapshot.
type Snapshot struct {
	DisplayMatch                   *DisplayMatch            `json:"displayMatch"`
	DiagnosticTarget               *DiscoveredDevice        `json:"diagnosticTarget"`
	ProfileStatus                  string                   `json:"profileStatus"`
	ProfileNotice                  string                   `json:"profileNotice"`
	TargetFingerprint              string                   `json:"targetFingerprint"`
	Devices                        []DiscoveredDevice       `json:"devices"`
	OfflineFavorites               []FavoriteDeviceRecord   `json:"offlineFavorites"`
	StarredDeviceIDs               []string                 `json:"starredDeviceIds"`
	IsScanning                     bool                     `json:"isScanning"`
	SelectedDeviceID               *string                  `json:"selectedDeviceId"`
	ResolvedTargetDeviceID         *string                  `json:"resolvedTargetDeviceId"`
	IsSelectedDeviceOffline        bool                     `json:"isSelectedDeviceOffline"`
	SessionState                   SessionState             `json:"sessionState"`
	SelectedMode                   string                   `json:"selectedMode"`
	SelectedPreset                 string                   `json:"selectedPreset"`
	SupportedExtendPresets         []string                 `json:"supportedExtendPresets"`
	MirrorAspectMode               string                   `json:"mirrorAspectMode"`
	MirrorResolutionPreset         string                   `json:"mirrorResolutionPreset"`
	SupportedMirrorPresets         []string                 `json:"supportedMirrorPresets"`
	WindowResolutionPreset         string                   `json:"windowResolutionPreset"`
	SupportedWindowPresets         []string                 `json:"supportedWindowPresets"`
	QualityTier                    string                   `json:"qualityTier"`
	QualityDetailDescription       string                   `json:"qualityDetailDescription"`
	AudioToTvEnabled               bool                     `json:"audioToTvEnabled"`
	AudioQualityHz                 uint32                   `json:"audioQualityHz"`
	DualAudioEnabled               bool                     `json:"dualAudioEnabled"`
	AudioShareStatus               AudioShareStatus         `json:"audioShareStatus"`
	VddStatus                      VddStatus                `json:"vddStatus"`
	PhysicalDisplays               []PhysicalDisplayInfo    `json:"physicalDisplays"`
	SelectedMirrorDisplayID        *uint32                  `json:"selectedMirrorDisplayId"`
	IsSelectedMirrorDisplayMissing bool                     `json:"isSelectedMirrorDisplayMissing"`
	ShareableWindows               []ShareableWindowInfo    `json:"shareableWindows"`
	SelectedWindowID               *uint64                  `json:"selectedWindowId"`
	Telemetry                      TelemetrySnapshot        `json:"telemetry"`
	IsSubmittingPin                bool                     `json:"isSubmittingPin"`
	PendingCertVerification        *PendingCertVerification `json:"pendingCertVerification"`
	LastError                      *string                  `json:"lastError"`
	TrayOnlyMode                   bool                     `json:"trayOnlyMode"`
	FixedFPS                       uint32                   `json:"fixedFps"`
	AutoReduceResolution           bool                     `json:"autoReduceResolution"`
	AppVersion                     string                   `json:"appVersion"`
}

// ParseSnapshot decodes a UiAppStateSnapshot JSON string from qsengine.
func ParseSnapshot(raw string) (Snapshot, error) {
	var s Snapshot
	if err := json.Unmarshal([]byte(raw), &s); err != nil {
		return Snapshot{}, err
	}
	if s.SessionState.Kind == "" {
		s.SessionState.Kind = "idle"
	}
	if s.SelectedMode == "" {
		s.SelectedMode = "extend"
	}
	if s.MirrorAspectMode == "fit16x9" {
		s.MirrorAspectMode = "fit_16x9"
	}
	if s.MirrorAspectMode == "" {
		s.MirrorAspectMode = "keep_native"
	}
	if s.QualityTier == "" {
		s.QualityTier = "high"
	}
	if s.VddStatus.Kind == "" {
		s.VddStatus.Kind = "not_installed"
	}
	if s.AudioShareStatus.Kind == "" {
		s.AudioShareStatus.Kind = "off"
	}
	return s, nil
}

// IsStarred reports whether deviceID is currently favorited.
func (s *Snapshot) IsStarred(deviceID string) bool {
	return slices.Contains(s.StarredDeviceIDs, deviceID)
}

// ResolvedTargetDevice returns the currently resolved online target device, if any.
func (s *Snapshot) ResolvedTargetDevice() *DiscoveredDevice {
	if s.ResolvedTargetDeviceID != nil {
		id := *s.ResolvedTargetDeviceID
		for i := range s.Devices {
			if s.Devices[i].ID == id {
				return &s.Devices[i]
			}
		}
	}
	if s.SelectedDeviceID != nil {
		id := *s.SelectedDeviceID
		for i := range s.Devices {
			if s.Devices[i].ID == id {
				return &s.Devices[i]
			}
		}
	}
	return nil
}

// SelectedWindow returns the currently selected ShareableWindowInfo, if any.
func (s *Snapshot) SelectedWindow() *ShareableWindowInfo {
	if s.SelectedWindowID == nil {
		return nil
	}
	id := *s.SelectedWindowID
	for i := range s.ShareableWindows {
		if s.ShareableWindows[i].ID == id {
			return &s.ShareableWindows[i]
		}
	}
	return nil
}

// SelectedMirrorDisplay returns the currently selected PhysicalDisplayInfo, if any.
func (s *Snapshot) SelectedMirrorDisplay() *PhysicalDisplayInfo {
	if s.SelectedMirrorDisplayID != nil {
		id := *s.SelectedMirrorDisplayID
		for i := range s.PhysicalDisplays {
			if s.PhysicalDisplays[i].ID == id {
				return &s.PhysicalDisplays[i]
			}
		}
	}
	if len(s.PhysicalDisplays) > 0 {
		return &s.PhysicalDisplays[0]
	}
	return nil
}

// IsActiveOrConnecting reports whether a cast session is connecting, PIN-pending, streaming, or reconnecting.
func (s *Snapshot) IsActiveOrConnecting() bool {
	switch s.SessionState.Kind {
	case "connecting", "pin_required", "streaming", "reconnecting_grace":
		return true
	default:
		return false
	}
}

// ExtendPresetLabel returns the localized macOS-aligned display title for a VirtualDisplayPreset ID.
func ExtendPresetLabel(id string) string {
	switch id {
	case "1080p60":
		return "1080p @ 60fps（极速低延迟）"
	case "4k_hidpi":
		return "4K HiDPI · 1080p 视野（推荐 4K 电视 · 锐利文字）"
	case "4k_2k_hidpi":
		return "4K HiDPI · 2K 视野（大桌面 · 细腻平衡）"
	case "4k60":
		return "4K 原生 1:1（3840×2160 · 界面较小）"
	default:
		return id
	}
}

// ResolutionPresetLabel returns the localized display title for a MirrorResolutionPreset ID.
func ResolutionPresetLabel(id string) string {
	if id == "native" {
		return "自动匹配目标屏（原生像素）"
	}
	switch id {
	case "1080p":
		return "1080p 流畅（1920×1080）"
	case "4k":
		return "4K 超清（3840×2160）"
	default:
		return id
	}
}
