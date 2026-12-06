# SWDV 460 - xmlbooks
# Builds a C++ program that prints the book titles from an XML file.
# Works on RedHat (gcc + libxml2-devel) and on Windows under Cygwin
# (gcc-g++, make, libxml2-devel).
#
#   make            build build/xmlbooks
#   make run        build, then print the titles from data/catalog.xml
#   make test       build, then check that all 12 catalog titles are printed
#   make publish    upload build/xmlbooks to Nexus (needs NEXUS_URL, NEXUS_USER, NEXUS_PASS)
#   make clean      remove build output

CXX       ?= g++
CXXFLAGS  ?= -std=c++17 -O2 -Wall -Wextra -pedantic
XML_CFLAGS := $(shell xml2-config --cflags 2>/dev/null || pkg-config --cflags libxml-2.0)
XML_LIBS   := $(shell xml2-config --libs 2>/dev/null   || pkg-config --libs libxml-2.0)

SRC_DIR   := src
BUILD_DIR := build
TARGET    := $(BUILD_DIR)/xmlbooks
SOURCES   := $(wildcard $(SRC_DIR)/*.cpp)
OBJECTS   := $(patsubst $(SRC_DIR)/%.cpp,$(BUILD_DIR)/%.o,$(SOURCES))
XML_FILE  ?= data/catalog.xml

# Nexus upload settings (Jenkins supplies these; see infra/linux/jenkins/*.xml)
NEXUS_URL  ?=
NEXUS_REPO ?= swdv460-raw
BUILD_NUMBER ?= local

.PHONY: all run test publish clean

all: $(TARGET)

$(TARGET): $(OBJECTS)
	$(CXX) $(CXXFLAGS) -o $@ $^ $(XML_LIBS)

$(BUILD_DIR)/%.o: $(SRC_DIR)/%.cpp | $(BUILD_DIR)
	$(CXX) $(CXXFLAGS) $(XML_CFLAGS) -c -o $@ $<

$(BUILD_DIR):
	mkdir -p $@

run: $(TARGET)
	./$(TARGET) $(XML_FILE)

test: $(TARGET)
	@./$(TARGET) data/catalog.xml > $(BUILD_DIR)/test-output.txt
	@cat $(BUILD_DIR)/test-output.txt
	@grep -q "XML Developer's Guide" $(BUILD_DIR)/test-output.txt
	@grep -q "Visual Studio 7: A Comprehensive Guide" $(BUILD_DIR)/test-output.txt
	@test "$$(grep -c '^  [0-9]*\. ' $(BUILD_DIR)/test-output.txt)" -eq 12
	@echo "TEST PASSED: 12 titles found"

publish: $(TARGET)
	@test -n "$(NEXUS_URL)"  || { echo "NEXUS_URL is not set";  exit 1; }
	@test -n "$(NEXUS_USER)" || { echo "NEXUS_USER is not set"; exit 1; }
	@test -n "$(NEXUS_PASS)" || { echo "NEXUS_PASS is not set"; exit 1; }
	curl --fail --silent --show-error -u "$$NEXUS_USER:$$NEXUS_PASS" \
	  --upload-file $(TARGET) \
	  "$(NEXUS_URL)/repository/$(NEXUS_REPO)/xmlbooks/$(BUILD_NUMBER)/xmlbooks"
	curl --fail --silent --show-error -u "$$NEXUS_USER:$$NEXUS_PASS" \
	  --upload-file $(TARGET) \
	  "$(NEXUS_URL)/repository/$(NEXUS_REPO)/xmlbooks/latest/xmlbooks"
	@echo "Published to $(NEXUS_URL)/repository/$(NEXUS_REPO)/xmlbooks/$(BUILD_NUMBER)/xmlbooks"

clean:
	rm -rf $(BUILD_DIR)
