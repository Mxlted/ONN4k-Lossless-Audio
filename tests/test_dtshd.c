/*
 * Unit tests for the host and packaged ARM builds of dtshd_passthrough.c.
 * Compile directly against src/dtshd/dtshd_passthrough.c with ASan + non-recoverable UBSan.
 */
#include "dtshd/fixtures.h"
#include "dtshd/framing.h"
#include "dtshd/bursts.h"
#include "dtshd/lifecycle.h"

int main(void)
{
    printf("Running dtshd_passthrough unit tests...\n");
    RUN_TEST(test_core_48k_44k1_and_golden_pd);
    RUN_TEST(test_32k_and_oversized_period_44k1);
    RUN_TEST(test_dtshd_ma_core_plus_exss);
    RUN_TEST(test_fragmented_dtshd);
    RUN_TEST(test_fragmented_alignment);
    RUN_TEST(test_fragmented_chains);
    RUN_TEST(test_seek_to_partial_core);
    RUN_TEST(test_seek_across_old_tail);
    RUN_TEST(test_padded_header_splits);
    RUN_TEST(test_zero_tail_is_payload);
    RUN_TEST(test_all_detectable_splits);
    RUN_TEST(test_fragment_lifecycle_and_limits);
    RUN_TEST(test_aligned_core_and_extensions);
    RUN_TEST(test_padded_core_consumption);
    RUN_TEST(test_16le_no_double_swap);
    RUN_TEST(test_14be_and_14le);
    RUN_TEST(test_standalone_and_truncated_exss);
    RUN_TEST(test_multi_frame_resync_and_trunc_recovery);
    RUN_TEST(test_oversized_au_core_fallback);
    RUN_TEST(test_max_payload_boundaries_and_clamping);
    RUN_TEST(test_oversized_coreless_clamped);
    RUN_TEST(test_odd_payload_length_be_and_le);
    RUN_TEST(test_null_negative_short_and_malformed_inputs);
    RUN_TEST(test_log_flood_protection);
    RUN_TEST(test_unaligned_in_and_out_buffers);
    RUN_TEST(test_lifecycle_stubs);

    printf("Results: %d/%d tests passed.\n", g_tests_run - g_tests_failed, g_tests_run);
    return g_tests_failed ? 1 : 0;
}
