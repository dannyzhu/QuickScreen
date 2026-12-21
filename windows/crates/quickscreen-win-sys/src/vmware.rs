//! VMwareResolutionSet replaces the entire guest layout. Change only an
//! unambiguous single-screen desktop, then own only the exact pair we requested.
use quickscreen_win_kit::VirtualDisplayError;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Screen {
    pub id: u32,
    pub main: bool,
    pub origin: (i32, i32),
    pub size: (u32, u32),
}

pub(crate) trait Tools {
    // None if any active display cannot be identified as VMware SVGA.
    fn screens(&self) -> Option<Vec<Screen>>;
    fn apply(&self, args: &[String]) -> Result<(), String>;
    fn wait(&self);
}

#[derive(Debug)]
pub(crate) struct Session {
    primary: Screen,
    secondary: Screen,
}

fn arguments(primary: Screen, extra: Option<(u32, u32)>) -> Vec<String> {
    let (w, h) = primary.size;
    let count = if extra.is_some() { 2 } else { 1 };
    let mut cmd = format!("0 {count} , 0 0 {w} {h}");
    if let Some((width, height)) = extra {
        cmd.push_str(&format!(" , {w} 0 {width} {height}"));
    }
    cmd.split_whitespace().map(String::from).collect()
}

impl Session {
    pub fn start(tools: &impl Tools, size: (u32, u32)) -> Result<Self, VirtualDisplayError> {
        let screens = tools.screens().unwrap_or_default();
        let primary = match screens.as_slice() {
            [p] if p.main && p.origin == (0, 0) => *p,
            _ => {
                return Err(VirtualDisplayError::DriverError(
                    "VMware 扩展需要单屏桌面。已有副屏时，请在「镜像屏幕」中选择该副屏。".into(),
                ))
            }
        };
        tools
            .apply(&arguments(primary, Some(size)))
            .map_err(VirtualDisplayError::DriverError)?;
        // Windows may still be arranging the screens after Tools exits.
        // Require the same layout twice before allowing capture.
        let mut previous = None;
        for _ in 0..40 {
            if let Some(current) = tools.screens() {
                if let [first, second] = current.as_slice() {
                    if *first == primary
                        && second.id != primary.id
                        && !second.main
                        && second.origin == (primary.size.0 as i32, 0)
                        && second.size == size
                    {
                        if previous == Some(*second) {
                            return Ok(Self {
                                primary,
                                secondary: *second,
                            });
                        }
                        previous = Some(*second);
                        tools.wait();
                        continue;
                    }
                }
            }
            previous = None;
            tools.wait();
        }
        Err(VirtualDisplayError::DriverError(
            "VMware 未生成可确认的副屏，已停止投屏。请检查 VMware Tools 和自动适配窗口设置，优先使用 1080p。".into()
        ))
    }

    /// Only an owned secondary may change. Never adopt an unrelated monitor
    /// even if its dimensions happen to match the requested mode.
    pub fn resize(
        &mut self,
        tools: &impl Tools,
        size: (u32, u32),
    ) -> Result<(), VirtualDisplayError> {
        let missing = VirtualDisplayError::DisplayNotFound(self.secondary.id);
        if !self.is_current(tools) {
            return Err(missing);
        }
        if size == self.secondary.size {
            return Ok(());
        }
        let result = tools.apply(&arguments(self.primary, Some(size)));
        let expected = Screen {
            size,
            ..self.secondary
        };
        let mut confirmed = false;
        for _ in 0..40 {
            let matches = tools.screens().as_deref() == Some(&[self.primary, expected][..]);
            if matches && confirmed {
                self.secondary = expected;
                return Ok(());
            }
            confirmed = matches;
            tools.wait();
        }
        if !self.is_current(tools) {
            return Err(missing);
        }
        Err(VirtualDisplayError::DriverError(
            result
                .err()
                .unwrap_or_else(|| "VMware 未应用新模式，已保留原副屏尺寸".into()),
        ))
    }

    pub fn display_id(&self) -> u32 {
        self.secondary.id
    }

    pub fn is_current(&self, tools: &impl Tools) -> bool {
        tools.screens().as_deref() == Some(&[self.primary, self.secondary][..])
    }

    pub fn restore(self, tools: &impl Tools) {
        if self.is_current(tools) {
            let _ = tools.apply(&arguments(self.primary, None));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    const MAIN: Screen = Screen {
        id: 7,
        main: true,
        origin: (0, 0),
        size: (2560, 1600),
    };
    const SECOND: Screen = Screen {
        id: 3,
        main: false,
        origin: (2560, 0),
        size: (1920, 1080),
    };

    struct Fake {
        screens: RefCell<Vec<Screen>>,
        after: Vec<Screen>,
        requests: RefCell<Vec<String>>,
    }
    impl Fake {
        fn new(after: Vec<Screen>) -> Self {
            Self {
                screens: RefCell::new(vec![MAIN]),
                after,
                requests: RefCell::default(),
            }
        }
    }
    impl Tools for Fake {
        fn screens(&self) -> Option<Vec<Screen>> {
            Some(self.screens.borrow().clone())
        }
        fn apply(&self, args: &[String]) -> Result<(), String> {
            self.requests.borrow_mut().push(args.join(" "));
            *self.screens.borrow_mut() = self.after.clone();
            Ok(())
        }
        fn wait(&self) {}
    }

    #[test]
    fn extend_only_the_new_screen_and_restore_original_pixels() {
        let tools = Fake::new(vec![MAIN, SECOND]);
        let session = Session::start(&tools, SECOND.size).unwrap();
        assert_eq!(session.display_id(), 3);
        session.restore(&tools);
        assert_eq!(
            *tools.requests.borrow(),
            [
                "0 2 , 0 0 2560 1600 , 2560 0 1920 1080",
                "0 1 , 0 0 2560 1600",
            ]
        );
    }

    #[test]
    fn resize_preserves_primary_and_requires_the_same_owned_secondary() {
        let mut tools = Fake::new(vec![MAIN, SECOND]);
        let mut session = Session::start(&tools, SECOND.size).unwrap();
        let wide = (3440, 1440);
        tools.after[1].size = wide;
        session.resize(&tools, wide).unwrap();
        assert!(session.is_current(&tools));
        assert_eq!(
            tools.requests.borrow()[1],
            "0 2 , 0 0 2560 1600 , 2560 0 3440 1440"
        );
        tools.after[1].id += 1;
        tools.after[1].size = SECOND.size;
        assert!(session.resize(&tools, SECOND.size).is_err());
        assert!(!session.is_current(&tools));
        assert!(session.resize(&tools, SECOND.size).is_err());
        assert_eq!(tools.requests.borrow().len(), 3);
    }

    #[test]
    fn leave_existing_or_manually_changed_layout_alone() {
        let tools = Fake::new(vec![MAIN, SECOND]);
        let session = Session::start(&tools, SECOND.size).unwrap();
        assert!(Session::start(&tools, SECOND.size).is_err());
        tools.screens.borrow_mut()[1].id += 1;
        assert!(!session.is_current(&tools));
        session.restore(&tools);
        assert_eq!(tools.requests.borrow().len(), 1);
    }

    #[test]
    fn never_capture_main_ambiguous_or_unexpected_screen() {
        for after in [
            vec![MAIN],
            vec![MAIN, SECOND, SECOND],
            vec![
                MAIN,
                Screen {
                    id: MAIN.id,
                    ..SECOND
                },
            ],
            vec![
                MAIN,
                Screen {
                    main: true,
                    ..SECOND
                },
            ],
            vec![
                MAIN,
                Screen {
                    origin: (0, 0),
                    ..SECOND
                },
            ],
            vec![
                MAIN,
                Screen {
                    size: (800, 600),
                    ..SECOND
                },
            ],
        ] {
            let tools = Fake::new(after);
            assert!(Session::start(&tools, SECOND.size).is_err());
        }
    }
}
