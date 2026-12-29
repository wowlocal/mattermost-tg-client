import time
import unittest
from decimal import Decimal
from unittest.mock import patch

from relay_browser import browser_run as run


class DecisionBrowserTests(unittest.TestCase):
    @patch.object(run, '_command_result')
    @patch.object(run, '_decide')
    def test_pending_return_never_enters_autonomous_actions(self, decide, command):
        command.return_value = dict(ok=True, url="https://shop.example/account", return_review="inspect",
                                    return_review_id="review", observation="Account")
        result = run._run(dict(goal="Open cart", success=dict(visible_text=["Cart"])), ("", "", ""), None)
        self.assertEqual(result["status"], "needs_agent")
        self.assertEqual(result["return_review_id"], "review")
        command.assert_called_once()
        decide.assert_not_called()

    def test_generic_add_requires_a_unique_button_on_the_named_product(self):
        page = run._page('TITLE: Oat milk\nELEMENTS (3):\n[0]<button>В корзину</button>\n'
                         '[1]<button>В корзину</button>\n[2]<link href="/checkout">Checkout</link>')
        kwargs = dict(values=[], items={'Oat milk': 1}, counts={'Oat milk': 0}, cart_path='/cart',
                      in_cart=False, can_back=False)
        self.assertEqual(run._actions(page, **kwargs), [])
        page = run.Page(page.title, page.text, page.scroll, page.elements[:1])
        self.assertEqual(run._actions(page, **kwargs), [run.Action('click', 'Add Oat milk to cart', 0, item='Oat milk')])
        self.assertEqual(run._actions(page, **{**kwargs, 'counts': None}), [])
        page = run._page('TITLE: Shop\nELEMENTS (1):\n[0]<link href="/add">В корзину</link>')
        self.assertEqual(run._actions(page, **{**kwargs, 'items': {}}), [])

    def test_cart_requires_observed_quantities_and_a_single_labelled_total(self):
        items = {'Oat milk': 2, 'Apples': 1}
        self.assertIsNone(run._cart_state('Oat milk 2 Cart total: 15', items))
        self.assertIsNone(run._cart_state('Oat milk × 2 Cart total: 10 Cart total: 15', items))
        self.assertIsNone(run._cart_state('Oat milk × 2 Cart total: 15…', items))
        self.assertEqual(run._cart_state('Oat milk × 2 Cart total: 15,25', items),
                         ({'Oat milk': 2, 'Apples': 0}, Decimal('15.25')))

    @patch.object(run, '_request_decision')
    def test_only_a_model_choice_from_the_current_request_can_run(self, request):
        actions = [run.Action('click', 'Oat milk', 9), run.Action('click', 'Whole milk', 20)]
        page = run.Page('Catalogue', 'Milk is available', '', ())
        request.side_effect = [run.InputTooLarge(), {'answers': {'next': {'choice': 'B',
                               'probabilities': {'A': 0.06, 'B': 0.92, 'H': 0.02}}}}]
        choice, error = run._decide(actions, page, 'Oat milk', '', ('http://local', 'clef', ''), time.monotonic() + 10)
        self.assertEqual((choice, error), (actions[1], ''))
        self.assertEqual(request.call_count, 2)
        request.side_effect = None
        request.return_value = {'answers': {'next': {'choice': 'click(42)', 'probabilities': {}}}}
        self.assertEqual(run._decide(actions, page, 'Oat milk', '', ('http://local', 'clef', ''), time.monotonic() + 10),
                         (None, 'invalid_decision'))

    @patch.object(run, '_command_result')
    @patch.object(run, '_decide')
    def test_cart_is_read_after_an_add_and_never_advanced_to_checkout(self, decide, command):
        def observation(path, title, elements, text):
            target = f'https://shop.example{path}'
            return {'ok': True, 'url': target,
                    'observation': f'URL: {target}\nTITLE: {title}\nELEMENTS ({len(elements)}):\n' +
                    '\n'.join(elements) + f'\nVISIBLE TEXT: {text}'}

        home = observation('/shop', 'Shop', ['[0]<link href="/cart">Cart</link>',
                           '[1]<link href="/item">Oat milk</link>'], 'Oat milk')
        cart_links = ['[0]<button>Checkout</button>', '[1]<link href="/shop">Shop</link>']
        empty = observation('/cart', 'Cart', cart_links, 'Cart is empty')
        item = observation('/item', 'Oat milk', ['[0]<link href="/cart">Cart</link>',
                           '[1]<button>Add to cart</button>'], 'Oat milk Unit price: $5')
        one = observation('/cart', 'Cart', cart_links, 'Oat milk × 1 Subtotal: $5.00')
        two = observation('/cart', 'Cart', cart_links, 'Oat milk × 2 Subtotal: $10.00')
        command.side_effect = [home, empty, empty, home, item, item, one, one, home, item, item, two, two]
        choices = iter(['Open cart', 'Shop', 'Oat milk', 'Add Oat milk to cart', 'Open cart',
                        'Shop', 'Oat milk', 'Add Oat milk to cart', 'Open cart'])

        def choose(actions, *_):
            label = next(choices)
            self.assertNotIn('Checkout', [action.label for action in actions])
            return next(action for action in actions if action.label == label), ''

        decide.side_effect = choose
        result = run._run({'url': 'https://shop.example/shop', 'goal': 'Add two Oat milk',
                           'success': {'url_path': '/cart'},
                           'cart': {'items': [{'name': 'Oat milk', 'quantity': 2}], 'max_subtotal': 10}},
                          ('http://local', 'clef', ''), None)
        self.assertEqual((result['status'], result['cart'], result['subtotal']), ('done', {'Oat milk': 2}, '10.00'))
        self.assertEqual([call.args[0] for call in command.call_args_list],
                         ['open', 'click', 'snapshot', 'click', 'click', 'click', 'click', 'snapshot',
                          'click', 'click', 'click', 'click', 'snapshot'])
