package main

import (
	"encoding/json"
	"fmt"
	"hash/fnv"
	"log"
	"net/http"
	"os"
	"regexp"
	"sort"
	"strings"
	"time"

	batchv1 "k8s.io/api/batch/v1"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/apimachinery/pkg/util/wait"
	"k8s.io/client-go/informers"
	"k8s.io/client-go/kubernetes"
	corelisters "k8s.io/client-go/listers/core/v1"
	"k8s.io/client-go/rest"
	"k8s.io/client-go/tools/cache"
)

const (
	labelPrefix     = "daemoncronjob.io/"
	labelParentName = labelPrefix + "name"
	labelParentUID  = labelPrefix + "uid"
	labelGroupKey   = labelPrefix + "group-label-key"
	labelGroupValue = labelPrefix + "group-value"
	labelPinnedNode = labelPrefix + "node"
	annGroupValueRaw = labelPrefix + "group-value-raw"
	childKindKey    = "CronJob.batch/v1"
	maxCronJobNameLen = 52
)

var dnsCleanup = regexp.MustCompile(`[^a-z0-9-]+`)

type syncRequest struct {
	Parent    map[string]interface{}     `json:"parent"`
	Children  map[string]json.RawMessage `json:"children"`
	Finalizing bool                      `json:"finalizing"`
}

type syncResponse struct {
	Status    map[string]interface{} `json:"status"`
	Children  []json.RawMessage      `json:"children"`
	Finalized *bool                  `json:"finalized,omitempty"`
}

type app struct {
	nodeLister corelisters.NodeLister
	nodeSynced cache.InformerSynced
}

func main() {
	addr := getenv("LISTEN_ADDR", ":8080")
	syncPath := getenv("SYNC_PATH", "/sync")

	cfg, err := rest.InClusterConfig()
	if err != nil {
		log.Fatalf("in-cluster config: %v", err)
	}
	clientset, err := kubernetes.NewForConfig(cfg)
	if err != nil {
		log.Fatalf("kubernetes client: %v", err)
	}

	resync := getenvDuration("NODE_INFORMER_RESYNC", 10*time.Minute)
	factory := informers.NewSharedInformerFactory(clientset, resync)
	nodeInformer := factory.Core().V1().Nodes().Informer()
	lister := factory.Core().V1().Nodes().Lister()
	factory.Start(wait.NeverStop)
	if !cache.WaitForCacheSync(wait.NeverStop, nodeInformer.HasSynced) {
		log.Fatal("node informer: initial cache sync failed")
	}
	log.Printf("node informer synced (NODE_INFORMER_RESYNC=%v)", resync)

	a := &app{nodeLister: lister, nodeSynced: nodeInformer.HasSynced}

	http.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})
	http.HandleFunc("/readyz", a.handleReadyz)
	http.HandleFunc(syncPath, a.handleSync)

	log.Printf("listening %s sync=%s", addr, syncPath)
	log.Fatal(http.ListenAndServe(addr, nil))
}

func (a *app) handleReadyz(w http.ResponseWriter, _ *http.Request) {
	if !a.nodeSynced() {
		http.Error(w, "node informer not synced", http.StatusServiceUnavailable)
		return
	}
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte("ok"))
}

func getenv(k, def string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return def
}

func getenvDuration(k string, def time.Duration) time.Duration {
	s := strings.TrimSpace(os.Getenv(k))
	if s == "" {
		return def
	}
	d, err := time.ParseDuration(s)
	if err != nil {
		log.Printf("invalid %s=%q, using default %v: %v", k, s, def, err)
		return def
	}
	return d
}

func (a *app) handleSync(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	var req syncRequest
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	resp, err := reconcile(a.nodeLister, &req)
	if err != nil {
		log.Printf("sync error: %v", err)
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(resp)
}

func reconcile(nodeLister corelisters.NodeLister, req *syncRequest) (*syncResponse, error) {
	parent := req.Parent
	if parent == nil {
		return nil, fmt.Errorf("missing parent")
	}
	meta, _ := parent["metadata"].(map[string]interface{})
	if meta == nil {
		return nil, fmt.Errorf("missing parent.metadata")
	}
	name, _ := meta["name"].(string)
	ns, _ := meta["namespace"].(string)
	uid, _ := meta["uid"].(string)
	if name == "" || ns == "" {
		return nil, fmt.Errorf("parent name/namespace required")
	}

	if req.Finalizing {
		prevStatus, _ := parent["status"].(map[string]interface{})
		statusOut := cloneShallow(prevStatus)
		if statusOut == nil {
			statusOut = map[string]interface{}{}
		}
		statusOut["phase"] = "finalized"
		statusOut["observedAt"] = time.Now().UTC().Format(time.RFC3339)
		done := true
		return &syncResponse{Status: statusOut, Children: []json.RawMessage{}, Finalized: &done}, nil
	}

	spec, _ := parent["spec"].(map[string]interface{})
	if spec == nil {
		return nil, fmt.Errorf("missing parent.spec")
	}

	tn, err := parseTargetNodes(spec)
	if err != nil {
		return nil, err
	}
	cronSpec, err := parseCronJobSpec(spec)
	if err != nil {
		return nil, err
	}

	nodePtrs, err := nodeLister.List(labels.Everything())
	if err != nil {
		return nil, fmt.Errorf("list nodes from informer: %w", err)
	}

	existingPin := parseExistingPins(req.Children, ns)
	groups, err := groupNodes(nodePtrs, tn)
	if err != nil {
		return nil, err
	}
	groupKeys := make([]string, 0, len(groups))
	for k := range groups {
		groupKeys = append(groupKeys, k)
	}
	sort.Strings(groupKeys)

	desired := make([]json.RawMessage, 0)
	statusGroups := make([]map[string]interface{}, 0)

	for _, groupValue := range groupKeys {
		nodeList := groups[groupValue]
		pin := existingPin[groupValue]
		if !pinStillValid(pin, nodeList) {
			pin = pickDefaultPin(nodeList)
		}
		if pin == "" {
			statusGroups = append(statusGroups, map[string]interface{}{
				"groupValue": groupValue,
				"pinnedNode": "",
				"reason":     "noReadyNodesInGroup",
			})
			continue
		}

		childName := cronJobChildName(name, groupValue)
		shortGV := shortenLabelValue(groupValue)
		labelsMap := map[string]string{
			labelParentName: name,
			labelParentUID:  uid,
			labelGroupKey:   tn.GroupByLabel,
			labelGroupValue: shortGV,
			labelPinnedNode: pin,
		}
		annotations := map[string]string{
			annGroupValueRaw: groupValue,
		}

		cronCopy := cronSpec.DeepCopy()
		template := &cronCopy.JobTemplate.Spec.Template
		template.Spec.NodeName = pin

		cj := batchv1.CronJob{
			TypeMeta: metav1.TypeMeta{APIVersion: "batch/v1", Kind: "CronJob"},
			ObjectMeta: metav1.ObjectMeta{
				Name:        childName,
				Namespace:   ns,
				Labels:      labelsMap,
				Annotations: annotations,
			},
			Spec: *cronCopy,
		}

		raw, err := json.Marshal(&cj)
		if err != nil {
			return nil, err
		}
		desired = append(desired, json.RawMessage(raw))
		statusGroups = append(statusGroups, map[string]interface{}{
			"groupValue":    shortGV,
			"groupValueRaw": groupValue,
			"pinnedNode":    pin,
			"cronJobName":   childName,
		})
	}

	sort.Slice(statusGroups, func(i, j int) bool {
		return fmt.Sprint(statusGroups[i]["groupValueRaw"]) < fmt.Sprint(statusGroups[j]["groupValueRaw"])
	})

	prevStatus, _ := parent["status"].(map[string]interface{})
	statusOut := cloneShallow(prevStatus)
	if statusOut == nil {
		statusOut = map[string]interface{}{}
	}
	statusOut["groups"] = statusGroups
	statusOut["observedAt"] = time.Now().UTC().Format(time.RFC3339)

	// Periodic resync: CompositeController spec.resyncPeriodSeconds only (no resyncAfterSeconds).
	return &syncResponse{Status: statusOut, Children: desired}, nil
}

func cloneShallow(m map[string]interface{}) map[string]interface{} {
	if m == nil {
		return nil
	}
	o := make(map[string]interface{}, len(m))
	for k, v := range m {
		o[k] = v
	}
	return o
}

type targetNodes struct {
	GroupByLabel  string                `json:"groupByLabel"`
	Selector      *metav1.LabelSelector `json:"selector,omitempty"`
	IncludeValues []string              `json:"includeValues,omitempty"`
	ExcludeValues []string              `json:"excludeValues,omitempty"`
	includeSet    map[string]struct{}
	excludeSet    map[string]struct{}
}

func parseTargetNodes(spec map[string]interface{}) (*targetNodes, error) {
	raw, err := json.Marshal(spec["targetNodes"])
	if err != nil {
		return nil, err
	}
	var tn targetNodes
	if err := json.Unmarshal(raw, &tn); err != nil {
		return nil, fmt.Errorf("targetNodes: %w", err)
	}
	tn.GroupByLabel = strings.TrimSpace(tn.GroupByLabel)
	if tn.GroupByLabel == "" {
		return nil, fmt.Errorf("spec.targetNodes.groupByLabel is required")
	}
	tn.includeSet = sliceToSet(tn.IncludeValues)
	tn.excludeSet = sliceToSet(tn.ExcludeValues)
	return &tn, nil
}

func sliceToSet(sl []string) map[string]struct{} {
	m := make(map[string]struct{})
	for _, s := range sl {
		t := strings.TrimSpace(s)
		if t != "" {
			m[t] = struct{}{}
		}
	}
	return m
}

func parseCronJobSpec(spec map[string]interface{}) (*batchv1.CronJobSpec, error) {
	raw, err := json.Marshal(spec["cronJob"])
	if err != nil {
		return nil, err
	}
	var cs batchv1.CronJobSpec
	if err := json.Unmarshal(raw, &cs); err != nil {
		return nil, fmt.Errorf("spec.cronJob: %w", err)
	}
	if strings.TrimSpace(cs.Schedule) == "" {
		return nil, fmt.Errorf("spec.cronJob.schedule is required")
	}
	return &cs, nil
}

func groupNodes(nodes []*corev1.Node, tn *targetNodes) (map[string][]*corev1.Node, error) {
	var sel labels.Selector
	if tn.Selector != nil && !isEmptySelector(tn.Selector) {
		var err error
		sel, err = metav1.LabelSelectorAsSelector(tn.Selector)
		if err != nil {
			return nil, fmt.Errorf("targetNodes.selector: %w", err)
		}
	}

	out := make(map[string][]*corev1.Node)
	for _, node := range nodes {
		if node == nil {
			continue
		}
		if sel != nil && !sel.Matches(labels.Set(node.Labels)) {
			continue
		}
		gv, ok := node.Labels[tn.GroupByLabel]
		if !ok || gv == "" {
			continue
		}
		if len(tn.includeSet) > 0 {
			if _, ok := tn.includeSet[gv]; !ok {
				continue
			}
		}
		if _, bad := tn.excludeSet[gv]; bad {
			continue
		}
		out[gv] = append(out[gv], node)
	}
	for k := range out {
		sort.Slice(out[k], func(i, j int) bool {
			return out[k][i].Name < out[k][j].Name
		})
	}
	return out, nil
}

func isEmptySelector(ls *metav1.LabelSelector) bool {
	return len(ls.MatchLabels) == 0 && len(ls.MatchExpressions) == 0
}

func nodeReady(n *corev1.Node) bool {
	for _, c := range n.Status.Conditions {
		if c.Type == corev1.NodeReady && c.Status == corev1.ConditionTrue {
			return true
		}
	}
	return false
}

func pinStillValid(pin string, nodeList []*corev1.Node) bool {
	if pin == "" {
		return false
	}
	for _, n := range nodeList {
		if n == nil || n.Name != pin {
			continue
		}
		return nodeReady(n)
	}
	return false
}

func pickDefaultPin(nodeList []*corev1.Node) string {
	for _, n := range nodeList {
		if n != nil && nodeReady(n) {
			return n.Name
		}
	}
	return ""
}

// Maps logical groupValue -> pinned node parsed from observed children (if any).
func parseExistingPins(children map[string]json.RawMessage, parentNS string) map[string]string {
	out := map[string]string{}
	if children == nil {
		return out
	}
	raw, ok := children[childKindKey]
	if !ok || len(raw) == 0 {
		return out
	}
	var cmap map[string]json.RawMessage
	if err := json.Unmarshal(raw, &cmap); err != nil {
		log.Printf("parse CronJob children: %v", err)
		return out
	}
	for key, blob := range cmap {
		nsChild, _, _ := splitChildKey(key, parentNS)
		var cj batchv1.CronJob
		if err := json.Unmarshal(blob, &cj); err != nil {
			continue
		}
		ns := nsChild
		if cj.Namespace != "" {
			ns = cj.Namespace
		}
		if ns != parentNS {
			continue
		}
		gv := strings.TrimSpace(cj.Annotations[annGroupValueRaw])
		if gv == "" {
			gv = cj.Labels[labelGroupValue]
		}
		if gv == "" {
			continue
		}
		pin := strings.TrimSpace(cj.Spec.JobTemplate.Spec.Template.Spec.NodeName)
		if pin != "" {
			out[gv] = pin
		}
	}
	return out
}

func splitChildKey(key, fallbackNS string) (namespace, name string, ok bool) {
	if idx := strings.Index(key, "/"); idx >= 0 {
		return key[:idx], key[idx+1:], true
	}
	return fallbackNS, key, true
}

func cronJobChildName(parentName, groupValue string) string {
	suffix := sanitizeSegment(groupValue)
	base := sanitizeSegment(parentName) + "-" + suffix
	if len(base) <= maxCronJobNameLen {
		return base
	}
	maxParent := maxCronJobNameLen - 1 - len(suffix)
	if maxParent < 8 {
		maxParent = 8
	}
	p := sanitizeSegment(parentName)
	if len(p) > maxParent {
		p = p[:maxParent]
	}
	return p + "-" + suffix
}

func sanitizeSegment(s string) string {
	s = strings.ToLower(strings.TrimSpace(s))
	s = dnsCleanup.ReplaceAllString(s, "-")
	s = strings.Trim(s, "-")
	if s == "" {
		s = "x"
	}
	return s
}

// Kubernetes label values max 63 chars; long group-by values get hash suffix + raw in annotation.
func shortenLabelValue(v string) string {
	if errs := validation.IsValidLabelValue(v); len(errs) == 0 {
		return v
	}
	hash := fmt.Sprintf("%08x", simpleHash(v))
	short := sanitizeSegment(v)
	if len(short) > 35 {
		short = short[:35]
	}
	labelVal := short + "-" + hash
	if len(labelVal) > 63 {
		labelVal = labelVal[:63]
	}
	return labelVal
}

func simpleHash(s string) uint32 {
	h := fnv.New32a()
	_, _ = h.Write([]byte(s))
	return h.Sum32()
}
