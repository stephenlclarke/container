# Runtime package inputs expire before delayed consumers

<!-- markdownlint-disable MD013 -->

## Problem

The package run for issue #303 failed while downloading `linux-service-workloads`. The Linux producer had completed, but its upload retained these required inputs for only one day. A delayed macOS job or a later package-only retry can therefore lose its inputs before it packages the same source revision.

## Required result

Keep the Linux service workload inputs for 30 days in both the reusable build and prebuilt package workflows. Keep the same-run download and source binding. Existing expired inputs require a fresh producer run; retrying only the package job cannot recreate them.

## Evidence

Run `47399738821`, package job: `Artifact not found for name: linux-service-workloads` on 7 December 2026. The workflow selected source `01763a1052068a4607a4898350f19e4d04de56b0` from 4 December. The last published runtime archive still predates that source.
