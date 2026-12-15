#!/bin/bash

# run-tests.sh
# Script to run File Provider tests for Enter Space
# Created by Claude on 8/24/25

set -e

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Project configuration
PROJECT_DIR="$(dirname "$(dirname "$0")")"
PROJECT_NAME="EnterSpace"
SCHEME_NAME="EnterSpace"
TEST_SCHEME_NAME="EnterSpaceTests"

echo -e "${GREEN}🚀 Starting File Provider Tests for Enter Space${NC}"
echo "Project Directory: $PROJECT_DIR"
echo

# Function to run xcodebuild command with proper error handling
run_xcodebuild() {
    local command="$1"
    local description="$2"
    
    echo -e "${YELLOW}▶ $description${NC}"
    
    if eval "$command"; then
        echo -e "${GREEN}✅ $description completed successfully${NC}"
        return 0
    else
        echo -e "${RED}❌ $description failed${NC}"
        return 1
    fi
}

# Function to check if simulator is available
check_simulator() {
    echo -e "${YELLOW}📱 Checking iOS Simulator availability${NC}"
    
    SIMULATOR=$(xcrun simctl list devices available iPhone | grep -E "iPhone [0-9]+" | head -1 | sed 's/.*(\([^)]*\)).*/\1/')
    
    if [ -z "$SIMULATOR" ]; then
        echo -e "${RED}❌ No iOS simulator available${NC}"
        return 1
    else
        echo -e "${GREEN}✅ Using simulator: $SIMULATOR${NC}"
        export SIMULATOR_ID="$SIMULATOR"
        return 0
    fi
}

# Function to build the project
build_project() {
    local platform="$1"
    local destination="$2"
    
    local build_cmd="xcodebuild -project '$PROJECT_DIR/$PROJECT_NAME.xcodeproj' \
                     -scheme '$SCHEME_NAME' \
                     -destination '$destination' \
                     -configuration Debug \
                     clean build"
    
    run_xcodebuild "$build_cmd" "Building $PROJECT_NAME for $platform"
}

# Function to run tests
run_tests() {
    local platform="$1"
    local destination="$2"
    local test_filter="$3"
    
    local test_cmd="xcodebuild -project '$PROJECT_DIR/$PROJECT_NAME.xcodeproj' \
                    -scheme '$SCHEME_NAME' \
                    -destination '$destination' \
                    -configuration Debug \
                    test"
    
    if [ -n "$test_filter" ]; then
        test_cmd="$test_cmd -only-testing:$test_filter"
    fi
    
    run_xcodebuild "$test_cmd" "Running tests for $platform"
}

# Function to generate test report
generate_test_report() {
    echo -e "${YELLOW}📊 Generating test report${NC}"
    
    # Look for test results
    local derived_data_path="$HOME/Library/Developer/Xcode/DerivedData"
    local test_results_path="$derived_data_path/$PROJECT_NAME-*/Logs/Test"
    
    if [ -d "$test_results_path" ]; then
        echo -e "${GREEN}✅ Test results found at: $test_results_path${NC}"
        
        # Find the latest test result bundle
        local latest_result=$(find "$test_results_path" -name "*.xcresult" -type d | head -1)
        if [ -n "$latest_result" ]; then
            echo "Latest test result bundle: $latest_result"
            
            # Extract test summary (requires xcparse or similar tool)
            if command -v xcparse &> /dev/null; then
                xcparse "$latest_result" --output-format json > test_results.json
                echo -e "${GREEN}✅ Test results exported to test_results.json${NC}"
            else
                echo -e "${YELLOW}⚠️ xcparse not available, skipping detailed report generation${NC}"
            fi
        fi
    else
        echo -e "${YELLOW}⚠️ No test results found${NC}"
    fi
}

# Main execution
main() {
    cd "$PROJECT_DIR"
    
    # Parse command line arguments
    PLATFORM="ios"
    TEST_FILTER=""
    SKIP_BUILD=false
    
    while [[ $# -gt 0 ]]; do
        case $1 in
            --platform)
                PLATFORM="$2"
                shift 2
                ;;
            --test)
                TEST_FILTER="$2"
                shift 2
                ;;
            --skip-build)
                SKIP_BUILD=true
                shift
                ;;
            --help)
                echo "Usage: $0 [options]"
                echo "Options:"
                echo "  --platform ios|macos    Target platform (default: ios)"
                echo "  --test TEST_NAME        Run specific test class or method"
                echo "  --skip-build           Skip build step"
                echo "  --help                 Show this help message"
                exit 0
                ;;
            *)
                echo -e "${RED}❌ Unknown option: $1${NC}"
                exit 1
                ;;
        esac
    done
    
    echo -e "${GREEN}🎯 Running tests for platform: $PLATFORM${NC}"
    
    # Set destination based on platform
    case $PLATFORM in
        ios)
            if ! check_simulator; then
                exit 1
            fi
            DESTINATION="platform=iOS Simulator,id=$SIMULATOR_ID"
            ;;
        macos)
            DESTINATION="platform=macOS"
            ;;
        *)
            echo -e "${RED}❌ Unsupported platform: $PLATFORM${NC}"
            exit 1
            ;;
    esac
    
    # Build project
    if [ "$SKIP_BUILD" = false ]; then
        if ! build_project "$PLATFORM" "$DESTINATION"; then
            exit 1
        fi
        echo
    fi
    
    # Run tests
    echo -e "${GREEN}🧪 Running File Provider Tests${NC}"
    if ! run_tests "$PLATFORM" "$DESTINATION" "$TEST_FILTER"; then
        echo -e "${RED}❌ Tests failed${NC}"
        exit 1
    fi
    
    echo
    generate_test_report
    
    echo
    echo -e "${GREEN}🎉 All tests completed successfully!${NC}"
}

# Check if script is being run directly
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
fi