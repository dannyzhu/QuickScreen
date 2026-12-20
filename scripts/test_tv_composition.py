import unittest

from check_tv_composition import inspect_layers


def dump(mode, source="3840.0 2160.0", frame="3840 2160"):
    return f"""
   framebufferSpace=ProjectionSpace{{bounds=Rect(0, 0, 1920, 1080)}}
Display 123 (active) HWC layers:
 #30
  rel 0 | 0 | {mode} | 0 | 0 0 {frame} | 0.0 0.0 {source} | 60.00 Hz
 com.quickscreen.tv/.MainActivity#10
  rel 0 | 1 | DEVICE | 0 | 0 0 3840 2160 | 0.0 0.0 1920.0 1080.0 | 60.00 Hz

+ Layer (#30) uid=10101
      activeBuffer=[3840x2160:2816,RGBA_8888]
+ Layer (com.quickscreen.tv/.MainActivity#10) uid=10101
      activeBuffer=[1920x1080:2816,RGBA_8888]
"""


class CompositionTest(unittest.TestCase):
    def test_uhd_source_and_output_do_not_prove_direct_scanout(self):
        self.assertFalse(inspect_layers(dump("CLIENT"), 10101).direct_uhd)
        self.assertTrue(inspect_layers(dump("DEVICE"), 10101).direct_uhd)
        self.assertFalse(inspect_layers(dump("DEVICE", source="1920.0 1080.0"), 10101).direct_uhd)
        self.assertFalse(inspect_layers(dump("DEVICE", frame="1920 1080"), 10101).direct_uhd)
        self.assertFalse(inspect_layers(dump("DEVICE"), 11111).direct_uhd)
        self.assertFalse(inspect_layers("", 10101).direct_uhd)
