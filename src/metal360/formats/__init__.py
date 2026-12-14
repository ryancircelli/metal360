# SPDX-License-Identifier: 0BSD
"""Readers for the Xbox 360 container formats metal360 consumes, written from
public format documentation only (see NOTICE / the research ledger)."""

from metal360.formats.stfs import StfsPackage, StfsHeader, read_stfs_header
from metal360.formats.svod import SvodHeader, SvodPackage, SvodStream, SvodVolumeDescriptor, read_svod_header
from metal360.formats.xdvdfs import Xdvdfs
from metal360.formats.xex import XexInfo, parse_xex_header

__all__ = [
    "Xdvdfs",
    "StfsPackage",
    "StfsHeader",
    "SvodHeader",
    "SvodPackage",
    "SvodStream",
    "SvodVolumeDescriptor",
    "XexInfo",
    "parse_xex_header",
    "read_stfs_header",
    "read_svod_header",
]
