# Copyright © 2025-2027 Apple Inc. and the container project authors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#   https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

ROOT_DIR := $(shell git rev-parse --show-toplevel)
LOCAL_DIR := $(ROOT_DIR)/.local
LOCAL_BIN_DIR := $(LOCAL_DIR)/bin

BUILDER_SHIM_REPO ?= https://github.com/stephenlclarke/container-builder-shim.git

# Protocol generation consumes source, whereas Package.swift records an OCI
# image tag. Keep the source revision immutable and paired with that image;
# current-* image tags are deliberately not Git refs.
BUILDER_SHIM_SOURCE_REF ?= 197083d4b299277d6c527d1df78910b263b879c6
PROTOC_VERSION := 26.1

# Protoc binary installation
PROTOC_ZIP := protoc-$(PROTOC_VERSION)-osx-universal_binary.zip
PROTOC := $(LOCAL_BIN_DIR)/protoc@$(PROTOC_VERSION)/protoc
$(PROTOC):
	@echo Downloading protocol buffers...
	@mkdir -p $(LOCAL_DIR)
	@curl -fsSLO https://github.com/protocolbuffers/protobuf/releases/download/v$(PROTOC_VERSION)/$(PROTOC_ZIP)
	@echo "15e7f530f3cb05e8a2751a8e3c5bff4ab88379ee0debc4be582c64ee88fe7ac4  $(PROTOC_ZIP)" | shasum -a 256 -c -
	@mkdir -p $(dir $@)
	@unzip -jo $(PROTOC_ZIP) bin/protoc -d $(dir $@)
	@unzip -o $(PROTOC_ZIP) 'include/*' -d $(dir $@)
	@rm -f $(PROTOC_ZIP)

PROTO_TOOLS = $(if $(CACHED_PROTO_TOOLS),$(CACHED_PROTO_TOOLS),$(BUILD_BIN_DIR))

.PHONY: protoc-gen-swift
protoc-gen-swift:
ifdef CACHED_PROTO_TOOLS
	@test -x "$(PROTO_TOOLS)/protoc-gen-swift" && test -x "$(PROTO_TOOLS)/protoc-gen-grpc-swift-2"
else
	@$(SWIFT) build -c $(BUILD_CONFIGURATION) --product protoc-gen-swift
	@$(SWIFT) build -c $(BUILD_CONFIGURATION) --product protoc-gen-grpc-swift-2
endif

.PHONY: protos
protos: $(PROTOC) protoc-gen-swift
	@echo Generating protocol buffers source code...
	@mkdir -p $(LOCAL_DIR)
	@if [ ! -d "$(LOCAL_DIR)/container-builder-shim" ]; then \
		git clone --filter=blob:none $(BUILDER_SHIM_REPO) "$(LOCAL_DIR)/container-builder-shim"; \
	fi
	@git -C "$(LOCAL_DIR)/container-builder-shim" fetch --depth 1 origin $(BUILDER_SHIM_SOURCE_REF)
	@git -C "$(LOCAL_DIR)/container-builder-shim" checkout --detach --quiet FETCH_HEAD
	@test "$$(git -C "$(LOCAL_DIR)/container-builder-shim" rev-parse HEAD)" = "$(BUILDER_SHIM_SOURCE_REF)"
	@$(PROTOC) $(LOCAL_DIR)/container-builder-shim/pkg/api/Builder.proto \
		--plugin=protoc-gen-grpc-swift=$(PROTO_TOOLS)/protoc-gen-grpc-swift-2 \
		--plugin=protoc-gen-swift=$(PROTO_TOOLS)/protoc-gen-swift \
		--proto_path=$(LOCAL_DIR)/container-builder-shim/pkg/api \
		--grpc-swift_out="Sources/ContainerBuild" \
		--grpc-swift_opt=Visibility=Public \
		--swift_out="Sources/ContainerBuild" \
		--swift_opt=Visibility=Public \
		-I.
	@"$(MAKE)" update-licenses

.PHONY: clean-proto-tools
clean-proto-tools:
	@echo Cleaning proto tools...
	@rm -rf $(LOCAL_DIR)/bin/protoc*
	@rm -rf $(LOCAL_DIR)/container-builder-shim
