-module(silico_npu_ids).

-export([
    is_known_npu_usb/2,
    is_known_npu_pci/3,
    is_nvidia_nvdla_compatible/1,
    is_nvidia_nvdla_driver/1,
    is_google_edgetpu_compatible/1,
    is_google_edgetpu_driver/1,
    is_google_edgetpu_node_name/1
]).

-spec is_known_npu_usb(non_neg_integer(), non_neg_integer()) -> boolean().
is_known_npu_usb(16#1a6e, 16#089a) -> true;
is_known_npu_usb(16#18d1, 16#9302) -> true;
is_known_npu_usb(16#03e7, 16#2150) -> true;
is_known_npu_usb(16#03e7, 16#2485) -> true;
is_known_npu_usb(16#03e7, 16#f63b) -> true;
is_known_npu_usb(16#2207, 16#1808) -> true;
is_known_npu_usb(_, _) -> false.

-spec is_known_npu_pci(non_neg_integer(), non_neg_integer(), non_neg_integer() | undefined) -> boolean().
is_known_npu_pci(16#1e60, D, _) when D =:= 16#2864; D =:= 16#45c4; D =:= 16#43a2; D =:= 16#26a2 -> true;
is_known_npu_pci(16#1ac1, 16#089a, _) -> true;
is_known_npu_pci(16#1ae0, 16#0027, S) when S =:= 16#004e; S =:= 16#004f -> true;
is_known_npu_pci(16#1ae0, D, _) when D =:= 16#005e; D =:= 16#0062; D =:= 16#0063; D =:= 16#006f; D =:= 16#0076 -> true;
is_known_npu_pci(16#8086, D, _) when D =:= 16#7d1d; D =:= 16#643e; D =:= 16#ad1d; D =:= 16#b03e; D =:= 16#fd3e; D =:= 16#d71d -> true;
is_known_npu_pci(16#1022, D, _) when D =:= 16#1502; D =:= 16#17f0; D =:= 16#17f2; D =:= 16#17f3; D =:= 16#1b0b; D =:= 16#1b0c -> true;
is_known_npu_pci(16#17cb, D, _) when D =:= 16#a100; D =:= 16#a080; D =:= 16#a110; D =:= 16#a111 -> true;
is_known_npu_pci(16#1fe9, D, _) when D =:= 16#0100; D =:= 16#0101 -> true;
is_known_npu_pci(16#1f9d, D, _) when D =:= 16#1100; D =:= 16#11aa; D =:= 16#0001 -> true;
is_known_npu_pci(16#1da3, D, _) when D =:= 16#0001; D =:= 16#1000; D =:= 16#1010; D =:= 16#1020; D =:= 16#1060; D =:= 16#1061; D =:= 16#1062; D =:= 16#1063 -> true;
is_known_npu_pci(16#1e52, D, _) when D =:= 16#faca; D =:= 16#401e; D =:= 16#b140 -> true;
is_known_npu_pci(16#1d87, 16#1808, _) -> true;
is_known_npu_pci(_, _, _) -> false.

-spec is_nvidia_nvdla_compatible(term()) -> boolean().
is_nvidia_nvdla_compatible(<<"nvidia,nvdla">>) ->
    true;
is_nvidia_nvdla_compatible(<<"nvidia,", Rest/binary>>) when byte_size(Rest) > 6 ->
    binary:part(Rest, byte_size(Rest) - 6, 6) =:= <<"-nvdla">>;
is_nvidia_nvdla_compatible(_) ->
    false.

-spec is_nvidia_nvdla_driver(term()) -> boolean().
is_nvidia_nvdla_driver(<<"nvdla">>) -> true;
is_nvidia_nvdla_driver(<<"nvhost-nvdla">>) -> true;
is_nvidia_nvdla_driver(<<"nvhost_nvdla">>) -> true;
is_nvidia_nvdla_driver(_) -> false.

-spec is_google_edgetpu_compatible(term()) -> boolean().
is_google_edgetpu_compatible(<<"google,darwinn">>) -> true;
is_google_edgetpu_compatible(<<"google,edgetpu">>) -> true;
is_google_edgetpu_compatible(<<"google,edgetpu-", Rest/binary>>) when byte_size(Rest) > 0 -> true;
is_google_edgetpu_compatible(<<"google,abrolhos">>) -> true;
is_google_edgetpu_compatible(<<"google,janeiro">>) -> true;
is_google_edgetpu_compatible(<<"google,rio">>) -> true;
is_google_edgetpu_compatible(<<"google,zucca">>) -> true;
is_google_edgetpu_compatible(_) -> false.

-spec is_google_edgetpu_driver(term()) -> boolean().
is_google_edgetpu_driver(<<"edgetpu_platform">>) -> true;
is_google_edgetpu_driver(<<"edgetpu-platform">>) -> true;
is_google_edgetpu_driver(<<"edgetpu">>) -> true;
is_google_edgetpu_driver(_) -> false.

-spec is_google_edgetpu_node_name(term()) -> boolean().
is_google_edgetpu_node_name(<<"abrolhos">>) -> true;
is_google_edgetpu_node_name(<<"janeiro">>) -> true;
is_google_edgetpu_node_name(<<"rio">>) -> true;
is_google_edgetpu_node_name(<<"zucca">>) -> true;
is_google_edgetpu_node_name("abrolhos") -> true;
is_google_edgetpu_node_name("janeiro") -> true;
is_google_edgetpu_node_name("rio") -> true;
is_google_edgetpu_node_name("zucca") -> true;
is_google_edgetpu_node_name(_) -> false.
